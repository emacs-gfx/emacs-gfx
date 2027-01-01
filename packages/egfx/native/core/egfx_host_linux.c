/* egfx_host_linux.c --- Native Linux Vulkan host (X11 & Wayland) for egfx  -*- c-file-style: "linux" -*-

   Zero -dev header dependencies: dynamically resolves libX11, libXext,
   libvulkan.so.1, libwayland-client, and in-process GTK4/GTK3 (GDK4/GDK3)
   symbols at runtime. Zero EGL / OpenGL / libwayland-egl dependencies.

   Supports:
   - X11 (classic X11 Emacs and PGTK Emacs on X11): outer clip Window + inner
     Vulkan Window for undistorted partial scrolling, 32-bit ARGB TrueColor
     visual when available, XShape input pass-through and bounding
     hole-punching, VK_KHR_xlib_surface on a dedicated render thread.
   - Wayland (native PGTK Emacs, GTK3 or GTK4): desynchronized wl_subsurface +
     VK_KHR_wayland_surface directly on wl_surface with empty input wl_region
     for pass-through, using modern `wl_proxy_marshal_flags' with automatic
     fallback to legacy `wl_proxy_marshal*' on older libwayland-client.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#define _GNU_SOURCE
#include "egfx_internal.h"
#include "egfx_host_fsm.h"
#include "egfx_gamepad.h"
#include "egfx_keymap.h"
#include "egfx_vk_mini.h"

#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

typedef unsigned long XID;
typedef XID Window;
typedef XID Colormap;
typedef XID Pixmap;
typedef int XBool;
typedef struct _XDisplay Display;

typedef struct {
	void *ext_data;
	unsigned long visualid;
	int c_class;
	unsigned long red_mask, green_mask, blue_mask;
	int bits_per_rgb;
	int map_entries;
} XVisual;

typedef struct {
	XVisual *visual;
	unsigned long visualid;
	int screen;
	int depth;
	int c_class;
	unsigned long red_mask, green_mask, blue_mask;
	int colormap_size;
	int bits_per_rgb;
} XVisualInfo;

typedef struct {
	Pixmap background_pixmap;
	unsigned long background_pixel;
	Pixmap border_pixmap;
	unsigned long border_pixel;
	int bit_gravity;
	int win_gravity;
	int backing_store;
	unsigned long backing_planes;
	unsigned long backing_pixel;
	XBool save_under;
	long event_mask;
	long do_not_propagate_mask;
	XBool override_redirect;
	Colormap colormap;
	XID cursor;
} XSetWindowAttributes;

typedef struct {
	short x, y;
	unsigned short width, height;
} XRectangle;

typedef struct {
	int type;
	unsigned long serial;
	XBool send_event;
	Display *display;
	Window window;
	Window root;
	Window subwindow;
	unsigned long time;
	int x, y;
	int x_root, y_root;
	unsigned int state;
	unsigned int detail; /* keycode or button */
	XBool same_screen;
} lx_xinput_ev_t;

typedef union {
	int type;
	lx_xinput_ev_t in;
	long pad[24];
} lx_xevent_t;

#define LX_KEY_PRESS       2
#define LX_KEY_RELEASE     3
#define LX_BUTTON_PRESS    4
#define LX_BUTTON_RELEASE  5
#define LX_MOTION_NOTIFY   6
#define LX_LEAVE_NOTIFY    8
#define LX_FOCUS_IN        9
#define LX_FOCUS_OUT       10
#define LX_MASK_KEY_PRESS  (1L << 0)
#define LX_MASK_KEY_REL    (1L << 1)
#define LX_MASK_BTN_PRESS  (1L << 2)
#define LX_MASK_BTN_REL    (1L << 3)
#define LX_MASK_LEAVE      (1L << 5)
#define LX_MASK_MOTION     (1L << 6)
#define LX_MASK_FOCUS      (1L << 21)
#define LX_REVERT_PARENT   2

#define LX_NONE            0L
#define LX_INPUT_OUTPUT    1
#define LX_ALLOC_NONE      0
#define LX_TRUE_COLOR      4
#define LX_CW_BACK_PIXMAP  (1UL << 0)
#define LX_CW_BORDER_PIX   (1UL << 3)
#define LX_CW_COLORMAP     (1UL << 13)
#define LX_SHAPE_SET       0
#define LX_SHAPE_SUBTRACT  3
#define LX_SHAPE_BOUNDING  0
#define LX_SHAPE_INPUT     2

typedef struct GList {
	void *data;
	struct GList *next;
	struct GList *prev;
} GList;

struct wl_display;
struct wl_proxy;
struct wl_event_queue;

typedef int (*lx_xerr_fn_t)(Display *, void *);

struct wl_message {
	const char *name;
	const char *signature;
	const struct wl_interface **types;
};

struct wl_interface {
	const char *name;
	int version;
	int method_count;
	const struct wl_message *methods;
	int event_count;
	const struct wl_message *events;
};

struct wl_registry_listener {
	void (*global)(void *data, struct wl_proxy *reg, uint32_t name,
	               const char *interface, uint32_t version);
	void (*global_remove)(void *data, struct wl_proxy *reg, uint32_t name);
};

struct wl_seat_listener {
	void (*capabilities)(void *data, struct wl_proxy *seat, uint32_t caps);
	void (*name)(void *data, struct wl_proxy *seat, const char *name);
};

struct wl_pointer_listener {
	void (*enter)(void *data, struct wl_proxy *ptr, uint32_t serial,
	              struct wl_proxy *surface, int32_t sx, int32_t sy);
	void (*leave)(void *data, struct wl_proxy *ptr, uint32_t serial,
	              struct wl_proxy *surface);
	void (*motion)(void *data, struct wl_proxy *ptr, uint32_t time,
	               int32_t sx, int32_t sy);
	void (*button)(void *data, struct wl_proxy *ptr, uint32_t serial,
	               uint32_t time, uint32_t button, uint32_t state);
	void (*axis)(void *data, struct wl_proxy *ptr, uint32_t time,
	             uint32_t axis, int32_t value);
	void (*frame)(void *data, struct wl_proxy *ptr);
	void (*axis_source)(void *data, struct wl_proxy *ptr, uint32_t source);
	void (*axis_stop)(void *data, struct wl_proxy *ptr, uint32_t time,
	                  uint32_t axis);
	void (*axis_discrete)(void *data, struct wl_proxy *ptr, uint32_t axis,
	                      int32_t discrete);
	void (*axis_value120)(void *data, struct wl_proxy *ptr, uint32_t axis,
	                      int32_t value120);
};

struct wl_cursor_image {
	uint32_t width;
	uint32_t height;
	uint32_t hotspot_x;
	uint32_t hotspot_y;
	uint32_t delay;
};

struct wl_cursor {
	unsigned int image_count;
	struct wl_cursor_image **images;
	char *name;
};

typedef struct {
	int type;
	void *window;
	int8_t send_event;
	uint32_t time;
	double x;
	double y;
	double *axes;
	unsigned int state;
} lx_gdk_event_motion_t;

typedef struct {
	int x, y, width, height;
} egfx_cairo_rect_t;

typedef struct {
	size_t      type;
	const char *type_name;
	uint32_t    class_size;
	uint32_t    instance_size;
} lx_gtype_query_t;

typedef struct {
	/* Signals (6) */
	void (*preedit_start)(void *ctx);
	void (*preedit_end)(void *ctx);
	void (*preedit_changed)(void *ctx);
	void (*commit)(void *ctx, const char *str);
	int  (*retrieve_surrounding)(void *ctx);
	int  (*delete_surrounding)(void *ctx, int offset, int n_chars);
	/* Virtual functions (10) */
	void (*set_client_window)(void *ctx, void *window);
	void (*get_preedit_string)(void *ctx, char **str, void **attrs, int *cursor_pos);
	int  (*filter_keypress)(void *ctx, void *event);
	void (*focus_in)(void *ctx);
	void (*focus_out)(void *ctx);
	void (*reset)(void *ctx);
	void (*set_cursor_location)(void *ctx, void *area);
	void (*set_use_preedit)(void *ctx, int use_preedit);
	void (*set_surrounding)(void *ctx, const char *text, int len, int cursor_index);
	int  (*get_surrounding)(void *ctx, char **text, int *cursor_index);
	/* GTK3 ABI padding (6) */
	void *reserved[6];
} lx_gtk_im_vtable_t;

typedef struct {
	int loaded;
	bool is_gtk4;
	void *x11, *xext, *vulkan, *wl_client, *wl_cursor;
	void *gtk4, *gtk, *gdk, *glib, *gobject, *gio, *cairo;

	Display *(*XOpenDisplay)(const char *);
	int (*XCloseDisplay)(Display *);
	int (*XDefaultScreen)(Display *);
	Window (*XRootWindow)(Display *, int);
	int (*XDefaultDepth)(Display *, int);
	XVisual *(*XDefaultVisual)(Display *, int);
	int (*XMatchVisualInfo)(Display *, int, int, int, XVisualInfo *);
	Colormap (*XCreateColormap)(Display *, Window, XVisual *, int);
	int (*XFreeColormap)(Display *, Colormap);
	Window (*XCreateWindow)(Display *, Window, int, int, unsigned int, unsigned int,
	                        unsigned int, int, unsigned int, XVisual *,
	                        unsigned long, XSetWindowAttributes *);
	int (*XDestroyWindow)(Display *, Window);
	int (*XMoveResizeWindow)(Display *, Window, int, int, unsigned int, unsigned int);
	int (*XMapWindow)(Display *, Window);
	int (*XUnmapWindow)(Display *, Window);
	int (*XRaiseWindow)(Display *, Window);
	int (*XFlush)(Display *);
	int (*XFree)(void *);
	int (*XReparentWindow)(Display *, Window, Window, int, int);
	int (*XSelectInput)(Display *, Window, long);
	int (*XPending)(Display *);
	int (*XNextEvent)(Display *, lx_xevent_t *);
	int (*XSetInputFocus)(Display *, Window, int, unsigned long);
	int (*XGetInputFocus)(Display *, Window *, int *);
	int (*XConnectionNumber)(Display *);
	lx_xerr_fn_t (*XSetErrorHandler)(lx_xerr_fn_t);
	XID (*XCreateFontCursor)(Display *, unsigned int);
	int (*XDefineCursor)(Display *, Window, XID);
	int (*XUndefineCursor)(Display *, Window);
	int (*XFreeCursor)(Display *, XID);
	unsigned long (*XInternAtom)(Display *, const char *, int);
	Window (*XGetSelectionOwner)(Display *, unsigned long);

	void (*XShapeCombineRectangles)(Display *, Window, int, int, int,
	                                XRectangle *, int, int, int);

	PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;

	/* Shared GTK3/GTK4 symbols */
	const char *(*gtk_window_get_title)(void *);
	int (*gtk_widget_get_visible)(void *);
	int (*gtk_window_is_active)(void *);
	const char *(*g_type_name)(uintptr_t);
	void (*g_object_unref)(void *);
	void *(*gdk_display_get_default)(void);
	int (*gdk_display_is_composited)(void *);
	struct wl_display *(*gdk_wayland_display_get_wl_display)(void *);

	/* GTK3 / GDK3 symbols */
	GList *(*gtk_window_list_toplevels)(void);
	int (*gtk_widget_get_allocated_width)(void *);
	int (*gtk_widget_get_allocated_height)(void *);
	void *(*gtk_widget_get_window)(void *);
	void *(*gdk_window_get_display)(void *);
	int (*gdk_window_get_scale_factor)(void *);
	void (*g_list_free)(GList *);
	unsigned long (*gdk_x11_window_get_xid)(void *);
	struct wl_proxy *(*gdk_wayland_window_get_wl_surface)(void *);
	void *(*gtk_box_new)(int, int);
	void *(*gtk_event_box_new)(void);
	void *(*gtk_fixed_new)(void);
	uintptr_t (*gtk_container_get_type)(void);
	int (*g_type_check_instance_is_a)(void *, uintptr_t);
	GList *(*gtk_container_get_children)(void *);
	void (*gtk_container_add)(void *, void *);
	void (*gtk_container_remove)(void *, void *);
	void (*gtk_fixed_put)(void *, void *, int, int);
	void (*gtk_fixed_move)(void *, void *, int, int);
	void (*gtk_widget_set_size_request)(void *, int, int);
	void (*gtk_widget_show)(void *);
	void (*gtk_widget_hide)(void *);
	void (*gtk_widget_destroy)(void *);
	void (*gtk_widget_queue_draw)(void *);
	void (*gtk_widget_queue_resize)(void *);
	int (*gtk_widget_translate_coordinates)(void *, void *, int, int, int *, int *);
	void *(*gtk_widget_get_parent)(void *);
	int (*gtk_widget_is_ancestor)(void *, void *);
	int (*gtk_widget_get_can_focus)(void *);
	void (*gtk_widget_grab_focus)(void *);
	void *(*gtk_window_get_focus)(void *);
	void (*gtk_window_set_focus)(void *, void *);
	void *(*g_object_ref_sink)(void *);
	void *(*g_object_get_data)(void *, const char *);
	void (*g_object_set_data)(void *, const char *, void *);
	unsigned long (*g_signal_connect_data)(void *, const char *, void *,
	                                       void *, void *, int);
	void (*g_signal_handler_disconnect)(void *, unsigned long);
	unsigned int (*g_idle_add)(int (*)(void *), void *);
	int (*g_source_remove)(unsigned int);
	void *(*gdk_keymap_get_for_display)(void *);
	unsigned int (*gdk_keymap_get_modifier_state)(void *);
	void *(*gdk_window_get_parent)(void *);
	void (*gdk_window_coords_to_parent)(void *, double, double, double *, double *);
	void (*gdk_window_lower)(void *);
	void (*gdk_window_raise)(void *);
	void (*gdk_window_shape_combine_region)(void *, const void *, int, int);
	void (*gdk_window_input_shape_combine_region)(void *, const void *, int, int);
	void *(*cairo_region_create_rectangle)(const egfx_cairo_rect_t *);
	int (*cairo_region_subtract_rectangle)(void *, const egfx_cairo_rect_t *);
	void (*cairo_region_destroy)(void *);
	size_t (*g_object_get_type)(void);
	void (*g_type_query)(size_t, lx_gtype_query_t *);
	void *(*g_type_class_ref)(size_t);
	void (*g_object_weak_ref)(void *, void (*)(void *, void *), void *);
	void (*g_object_weak_unref)(void *, void (*)(void *, void *), void *);
	size_t (*gtk_im_context_get_type)(void);
	size_t (*gtk_im_multicontext_get_type)(void);
	void (*gtk_im_context_set_cursor_location)(void *, const egfx_cairo_rect_t *);

	/* GTK4 / GDK4 / GListModel symbols */
	void *(*gtk_window_get_toplevels)(void);
	unsigned int (*g_list_model_get_n_items)(void *);
	void *(*g_list_model_get_item)(void *, unsigned int);
	int (*gtk_widget_get_width)(void *);
	int (*gtk_widget_get_height)(void *);
	void *(*gtk_native_get_surface)(void *);
	void *(*gdk_surface_get_display)(void *);
	int (*gdk_surface_get_scale_factor)(void *);
	unsigned long (*gdk_x11_surface_get_xid)(void *);
	struct wl_proxy *(*gdk_wayland_surface_get_wl_surface)(void *);

	int (*wl_display_roundtrip)(struct wl_display *);
	int (*wl_display_roundtrip_queue)(struct wl_display *, struct wl_event_queue *);
	struct wl_event_queue *(*wl_display_create_queue)(struct wl_display *);
	void (*wl_event_queue_destroy)(struct wl_event_queue *);
	void (*wl_proxy_set_queue)(struct wl_proxy *, struct wl_event_queue *);
	void *(*wl_proxy_create_wrapper)(void *);
	void (*wl_proxy_wrapper_destroy)(void *);
	int (*wl_display_flush)(struct wl_display *);
	int (*wl_proxy_add_listener)(struct wl_proxy *, void (**)(void), void *);
	void (*wl_proxy_destroy)(struct wl_proxy *);
	uint32_t (*wl_proxy_get_version)(struct wl_proxy *);
	struct wl_proxy *(*wl_proxy_marshal_flags)(
		struct wl_proxy *, uint32_t, const struct wl_interface *,
		uint32_t, uint32_t, ...);
	void (*wl_proxy_marshal)(struct wl_proxy *, uint32_t, ...);
	struct wl_proxy *(*wl_proxy_marshal_constructor)(
		struct wl_proxy *, uint32_t, const struct wl_interface *, ...);
	struct wl_proxy *(*wl_proxy_marshal_constructor_versioned)(
		struct wl_proxy *, uint32_t, const struct wl_interface *, uint32_t, ...);
	const struct wl_interface *wl_registry_iface;
	const struct wl_interface *wl_compositor_iface;
	const struct wl_interface *wl_subcompositor_iface;
	const struct wl_interface *wl_surface_iface;
	const struct wl_interface *wl_subsurface_iface;
	const struct wl_interface *wl_region_iface;
	const struct wl_interface *wl_seat_iface;
	const struct wl_interface *wl_pointer_iface;
	const struct wl_interface *wl_shm_iface;
	void *(*wl_cursor_theme_load)(const char *, int, struct wl_proxy *);
	void (*wl_cursor_theme_destroy)(void *);
	struct wl_cursor *(*wl_cursor_theme_get_cursor)(void *, const char *);
	struct wl_proxy *(*wl_cursor_image_get_buffer)(struct wl_cursor_image *);
} egfx_lx_libs_t;

#define LX_WL_MARSHAL_FLAG_DESTROY (1u << 0)

static egfx_lx_libs_t g_lx;

/* Lock-free registry of our own background X11 Display connections so our
   non-fatal X11 error handler suppresses BadWindow/BadMatch on our threads
   without interfering with Emacs's own Display error handling. */
#define LX_MAX_DPYS 64
static _Atomic uintptr_t g_lx_our_dpys[LX_MAX_DPYS];
static pthread_mutex_t   g_lx_xerr_mu = PTHREAD_MUTEX_INITIALIZER;
static lx_xerr_fn_t      g_lx_prev_xerr = NULL;
static bool              g_lx_xerr_installed = false;

static int
lx_x11_error_handler (Display *dpy, void *ev)
{
	uintptr_t target = (uintptr_t) dpy;
	for (int i = 0; i < LX_MAX_DPYS; i++) {
		if (atomic_load_explicit(&g_lx_our_dpys[i], memory_order_acquire) == target)
			return 0;
	}
	if (g_lx_prev_xerr)
		return g_lx_prev_xerr(dpy, ev);
	return 0;
}

static void
lx_register_dpy (Display *dpy)
{
	if (!dpy)
		return;
	pthread_mutex_lock(&g_lx_xerr_mu);
	if (!g_lx_xerr_installed && g_lx.XSetErrorHandler) {
		g_lx_prev_xerr = g_lx.XSetErrorHandler(lx_x11_error_handler);
		g_lx_xerr_installed = true;
	}
	pthread_mutex_unlock(&g_lx_xerr_mu);
	uintptr_t val = (uintptr_t) dpy;
	for (int i = 0; i < LX_MAX_DPYS; i++) {
		uintptr_t expected = 0;
		if (atomic_compare_exchange_strong_explicit(
			    &g_lx_our_dpys[i], &expected, val,
			    memory_order_acq_rel, memory_order_relaxed))
			return;
	}
}

static void
lx_unregister_dpy (Display *dpy)
{
	if (!dpy)
		return;
	uintptr_t target = (uintptr_t) dpy;
	for (int i = 0; i < LX_MAX_DPYS; i++) {
		uintptr_t expected = target;
		if (atomic_compare_exchange_strong_explicit(
			    &g_lx_our_dpys[i], &expected, 0,
			    memory_order_acq_rel, memory_order_relaxed))
			return;
	}
}

static uint64_t
lx_mono_ns (void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t) ts.tv_sec * 1000000000ULL + (uint64_t) ts.tv_nsec;
}

static void
lx_cond_init_monotonic (pthread_cond_t *cv)
{
	pthread_condattr_t attr;
	if (pthread_condattr_init(&attr) == 0) {
		pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
		pthread_cond_init(cv, &attr);
		pthread_condattr_destroy(&attr);
	} else {
		pthread_cond_init(cv, NULL);
	}
}

/* Process-wide shared Vulkan 1.0 instance + device singleton. */
typedef struct {
	bool attempted;
	bool ready;
	bool has_xlib;
	bool has_wayland;
	VkInstance instance;
	VkPhysicalDevice phys_dev;
	VkDevice device;
	VkQueue queue;
	uint32_t qfam;
	PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;
	PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr;
	PFN_vkCreateXlibSurfaceKHR vkCreateXlibSurfaceKHR;
	PFN_vkCreateWaylandSurfaceKHR vkCreateWaylandSurfaceKHR;
	PFN_vkDestroySurfaceKHR vkDestroySurfaceKHR;
	PFN_vkGetPhysicalDeviceSurfaceSupportKHR vkGetPhysicalDeviceSurfaceSupportKHR;
} egfx_lx_vk_t;

static pthread_mutex_t g_vk_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_lx_vk_t g_vk;

static void *
lx_dlopen_any (const char *const *names, int flags)
{
	for (int i = 0; names[i]; i++) {
		void *h = dlopen(names[i], flags);
		if (h)
			return h;
	}
	return NULL;
}

static void
lx_ensure_libs (void)
{
	if (g_lx.loaded)
		return;
	g_lx.loaded = 1;

	static const char *const x11_n[]  = { "libX11.so.6", "libX11.so", NULL };
	static const char *const xext_n[] = { "libXext.so.6", "libXext.so", NULL };
	static const char *const vk_n[]   = { "libvulkan.so.1", "libvulkan.so", NULL };
	static const char *const wl_n[]   = { "libwayland-client.so.0", "libwayland-client.so", NULL };
	static const char *const wlc_n[]  = { "libwayland-cursor.so.0", "libwayland-cursor.so", NULL };
	static const char *const gtk4_n[] = { "libgtk-4.so.1", "libgtk-4.so", NULL };
	static const char *const gtk_n[]  = { "libgtk-3.so.0", "libgtk-3.so", NULL };
	static const char *const gdk_n[]  = { "libgdk-3.so.0", "libgdk-3.so", NULL };
	static const char *const glb_n[]  = { "libglib-2.0.so.0", "libglib-2.0.so", NULL };
	static const char *const gob_n[]  = { "libgobject-2.0.so.0", "libgobject-2.0.so", NULL };
	static const char *const gio_n[]  = { "libgio-2.0.so.0", "libgio-2.0.so", NULL };
	static const char *const cai_n[]  = { "libcairo.so.2", "libcairo.so", NULL };

	g_lx.x11       = lx_dlopen_any(x11_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.xext      = lx_dlopen_any(xext_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.vulkan    = lx_dlopen_any(vk_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.wl_client = lx_dlopen_any(wl_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.wl_cursor = lx_dlopen_any(wlc_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.gtk4      = lx_dlopen_any(gtk4_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gtk       = lx_dlopen_any(gtk_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gdk       = lx_dlopen_any(gdk_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.glib      = lx_dlopen_any(glb_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gobject   = lx_dlopen_any(gob_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gio       = lx_dlopen_any(gio_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.cairo     = lx_dlopen_any(cai_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.is_gtk4   = (g_lx.gtk4 != NULL && g_lx.gtk == NULL);

#define SYM(lib, f, n) do { if (lib) *(void **) (&g_lx.f) = dlsym((lib), (n)); } while (0)
#define PSYM(lib, f, n) do { \
	void *_p = (lib) ? dlsym((lib), (n)) : NULL; \
	if (!_p) _p = dlsym(RTLD_DEFAULT, (n)); \
	*(void **) (&g_lx.f) = _p; \
} while (0)
	SYM(g_lx.x11, XOpenDisplay, "XOpenDisplay");
	SYM(g_lx.x11, XCloseDisplay, "XCloseDisplay");
	SYM(g_lx.x11, XDefaultScreen, "XDefaultScreen");
	SYM(g_lx.x11, XRootWindow, "XRootWindow");
	SYM(g_lx.x11, XDefaultDepth, "XDefaultDepth");
	SYM(g_lx.x11, XDefaultVisual, "XDefaultVisual");
	SYM(g_lx.x11, XMatchVisualInfo, "XMatchVisualInfo");
	SYM(g_lx.x11, XCreateColormap, "XCreateColormap");
	SYM(g_lx.x11, XFreeColormap, "XFreeColormap");
	SYM(g_lx.x11, XCreateWindow, "XCreateWindow");
	SYM(g_lx.x11, XDestroyWindow, "XDestroyWindow");
	SYM(g_lx.x11, XMoveResizeWindow, "XMoveResizeWindow");
	SYM(g_lx.x11, XMapWindow, "XMapWindow");
	SYM(g_lx.x11, XUnmapWindow, "XUnmapWindow");
	SYM(g_lx.x11, XRaiseWindow, "XRaiseWindow");
	SYM(g_lx.x11, XFlush, "XFlush");
	SYM(g_lx.x11, XFree, "XFree");
	SYM(g_lx.x11, XReparentWindow, "XReparentWindow");
	SYM(g_lx.x11, XSelectInput, "XSelectInput");
	SYM(g_lx.x11, XPending, "XPending");
	SYM(g_lx.x11, XNextEvent, "XNextEvent");
	SYM(g_lx.x11, XSetInputFocus, "XSetInputFocus");
	SYM(g_lx.x11, XGetInputFocus, "XGetInputFocus");
	SYM(g_lx.x11, XConnectionNumber, "XConnectionNumber");
	SYM(g_lx.x11, XSetErrorHandler, "XSetErrorHandler");
	SYM(g_lx.x11, XCreateFontCursor, "XCreateFontCursor");
	SYM(g_lx.x11, XDefineCursor, "XDefineCursor");
	SYM(g_lx.x11, XUndefineCursor, "XUndefineCursor");
	SYM(g_lx.x11, XFreeCursor, "XFreeCursor");
	SYM(g_lx.x11, XInternAtom, "XInternAtom");
	SYM(g_lx.x11, XGetSelectionOwner, "XGetSelectionOwner");
	SYM(g_lx.xext, XShapeCombineRectangles, "XShapeCombineRectangles");
	SYM(g_lx.vulkan, vkGetInstanceProcAddr, "vkGetInstanceProcAddr");

	void *gtk_active = g_lx.is_gtk4 ? g_lx.gtk4 : g_lx.gtk;
	void *gdk_active = g_lx.is_gtk4 ? g_lx.gtk4 : g_lx.gdk;
	PSYM(gtk_active, gtk_window_get_title, "gtk_window_get_title");
	PSYM(gtk_active, gtk_widget_get_visible, "gtk_widget_get_visible");
	PSYM(gtk_active, gtk_window_is_active, "gtk_window_is_active");
	PSYM(g_lx.gobject, g_type_name, "g_type_name");
	PSYM(g_lx.gobject, g_object_unref, "g_object_unref");
	PSYM(gdk_active, gdk_display_get_default, "gdk_display_get_default");
	PSYM(gdk_active, gdk_display_is_composited, "gdk_display_is_composited");
	PSYM(gdk_active, gdk_wayland_display_get_wl_display, "gdk_wayland_display_get_wl_display");

	if (g_lx.is_gtk4) {
		PSYM(g_lx.gtk4, gtk_window_get_toplevels, "gtk_window_get_toplevels");
		PSYM(g_lx.gio, g_list_model_get_n_items, "g_list_model_get_n_items");
		PSYM(g_lx.gio, g_list_model_get_item, "g_list_model_get_item");
		PSYM(g_lx.gtk4, gtk_widget_get_width, "gtk_widget_get_width");
		PSYM(g_lx.gtk4, gtk_widget_get_height, "gtk_widget_get_height");
		PSYM(g_lx.gtk4, gtk_native_get_surface, "gtk_native_get_surface");
		PSYM(g_lx.gtk4, gdk_surface_get_display, "gdk_surface_get_display");
		PSYM(g_lx.gtk4, gdk_surface_get_scale_factor, "gdk_surface_get_scale_factor");
		PSYM(g_lx.gtk4, gdk_x11_surface_get_xid, "gdk_x11_surface_get_xid");
		PSYM(g_lx.gtk4, gdk_wayland_surface_get_wl_surface, "gdk_wayland_surface_get_wl_surface");
	} else {
		PSYM(g_lx.gtk, gtk_window_list_toplevels, "gtk_window_list_toplevels");
		PSYM(g_lx.gtk, gtk_widget_get_allocated_width, "gtk_widget_get_allocated_width");
		PSYM(g_lx.gtk, gtk_widget_get_allocated_height, "gtk_widget_get_allocated_height");
		PSYM(g_lx.gtk, gtk_widget_get_window, "gtk_widget_get_window");
		PSYM(g_lx.gdk, gdk_window_get_display, "gdk_window_get_display");
		PSYM(g_lx.gdk, gdk_window_get_scale_factor, "gdk_window_get_scale_factor");
		PSYM(g_lx.glib, g_list_free, "g_list_free");
		PSYM(g_lx.gdk, gdk_x11_window_get_xid, "gdk_x11_window_get_xid");
		PSYM(g_lx.gdk, gdk_wayland_window_get_wl_surface, "gdk_wayland_window_get_wl_surface");
		PSYM(g_lx.gtk, gtk_box_new, "gtk_box_new");
		PSYM(g_lx.gtk, gtk_event_box_new, "gtk_event_box_new");
		PSYM(g_lx.gtk, gtk_fixed_new, "gtk_fixed_new");
		PSYM(g_lx.gtk, gtk_container_get_type, "gtk_container_get_type");
		PSYM(g_lx.gobject, g_type_check_instance_is_a, "g_type_check_instance_is_a");
		PSYM(g_lx.gtk, gtk_container_get_children, "gtk_container_get_children");
		PSYM(g_lx.gtk, gtk_container_add, "gtk_container_add");
		PSYM(g_lx.gtk, gtk_container_remove, "gtk_container_remove");
		PSYM(g_lx.gtk, gtk_fixed_put, "gtk_fixed_put");
		PSYM(g_lx.gtk, gtk_fixed_move, "gtk_fixed_move");
		PSYM(g_lx.gtk, gtk_widget_set_size_request, "gtk_widget_set_size_request");
		PSYM(g_lx.gtk, gtk_widget_show, "gtk_widget_show");
		PSYM(g_lx.gtk, gtk_widget_hide, "gtk_widget_hide");
		PSYM(g_lx.gtk, gtk_widget_destroy, "gtk_widget_destroy");
		PSYM(g_lx.gtk, gtk_widget_queue_draw, "gtk_widget_queue_draw");
		PSYM(g_lx.gtk, gtk_widget_queue_resize, "gtk_widget_queue_resize");
		PSYM(g_lx.gtk, gtk_widget_translate_coordinates, "gtk_widget_translate_coordinates");
		PSYM(g_lx.gtk, gtk_widget_get_parent, "gtk_widget_get_parent");
		PSYM(g_lx.gtk, gtk_widget_is_ancestor, "gtk_widget_is_ancestor");
		PSYM(g_lx.gtk, gtk_widget_get_can_focus, "gtk_widget_get_can_focus");
		PSYM(g_lx.gtk, gtk_widget_grab_focus, "gtk_widget_grab_focus");
		PSYM(g_lx.gtk, gtk_window_get_focus, "gtk_window_get_focus");
		PSYM(g_lx.gtk, gtk_window_set_focus, "gtk_window_set_focus");
		PSYM(g_lx.gobject, g_object_ref_sink, "g_object_ref_sink");
		PSYM(g_lx.gobject, g_object_get_data, "g_object_get_data");
		PSYM(g_lx.gobject, g_object_set_data, "g_object_set_data");
		PSYM(g_lx.gobject, g_signal_connect_data, "g_signal_connect_data");
		PSYM(g_lx.gobject, g_signal_handler_disconnect, "g_signal_handler_disconnect");
		PSYM(g_lx.glib, g_idle_add, "g_idle_add");
		PSYM(g_lx.glib, g_source_remove, "g_source_remove");
		PSYM(g_lx.gdk, gdk_keymap_get_for_display, "gdk_keymap_get_for_display");
		PSYM(g_lx.gdk, gdk_keymap_get_modifier_state, "gdk_keymap_get_modifier_state");
		PSYM(g_lx.gdk, gdk_window_get_parent, "gdk_window_get_parent");
		PSYM(g_lx.gdk, gdk_window_coords_to_parent, "gdk_window_coords_to_parent");
		PSYM(g_lx.gdk, gdk_window_lower, "gdk_window_lower");
		PSYM(g_lx.gdk, gdk_window_raise, "gdk_window_raise");
		PSYM(g_lx.gdk, gdk_window_shape_combine_region, "gdk_window_shape_combine_region");
		PSYM(g_lx.gdk, gdk_window_input_shape_combine_region, "gdk_window_input_shape_combine_region");
		PSYM(g_lx.cairo, cairo_region_create_rectangle, "cairo_region_create_rectangle");
		PSYM(g_lx.cairo, cairo_region_subtract_rectangle, "cairo_region_subtract_rectangle");
		PSYM(g_lx.cairo, cairo_region_destroy, "cairo_region_destroy");
		PSYM(g_lx.gobject, g_object_get_type, "g_object_get_type");
		PSYM(g_lx.gobject, g_type_query, "g_type_query");
		PSYM(g_lx.gobject, g_type_class_ref, "g_type_class_ref");
		PSYM(g_lx.gobject, g_object_weak_ref, "g_object_weak_ref");
		PSYM(g_lx.gobject, g_object_weak_unref, "g_object_weak_unref");
		PSYM(g_lx.gtk, gtk_im_context_get_type, "gtk_im_context_get_type");
		PSYM(g_lx.gtk, gtk_im_multicontext_get_type, "gtk_im_multicontext_get_type");
		PSYM(g_lx.gtk, gtk_im_context_set_cursor_location, "gtk_im_context_set_cursor_location");
	}

	SYM(g_lx.wl_client, wl_display_roundtrip, "wl_display_roundtrip");
	SYM(g_lx.wl_client, wl_display_roundtrip_queue, "wl_display_roundtrip_queue");
	SYM(g_lx.wl_client, wl_display_create_queue, "wl_display_create_queue");
	SYM(g_lx.wl_client, wl_event_queue_destroy, "wl_event_queue_destroy");
	SYM(g_lx.wl_client, wl_proxy_set_queue, "wl_proxy_set_queue");
	SYM(g_lx.wl_client, wl_proxy_create_wrapper, "wl_proxy_create_wrapper");
	SYM(g_lx.wl_client, wl_proxy_wrapper_destroy, "wl_proxy_wrapper_destroy");
	SYM(g_lx.wl_client, wl_display_flush, "wl_display_flush");
	SYM(g_lx.wl_client, wl_proxy_add_listener, "wl_proxy_add_listener");
	SYM(g_lx.wl_client, wl_proxy_destroy, "wl_proxy_destroy");
	SYM(g_lx.wl_client, wl_proxy_get_version, "wl_proxy_get_version");
	SYM(g_lx.wl_client, wl_proxy_marshal_flags, "wl_proxy_marshal_flags");
	SYM(g_lx.wl_client, wl_proxy_marshal, "wl_proxy_marshal");
	SYM(g_lx.wl_client, wl_proxy_marshal_constructor, "wl_proxy_marshal_constructor");
	SYM(g_lx.wl_client, wl_proxy_marshal_constructor_versioned, "wl_proxy_marshal_constructor_versioned");
	SYM(g_lx.wl_client, wl_registry_iface, "wl_registry_interface");
	SYM(g_lx.wl_client, wl_compositor_iface, "wl_compositor_interface");
	SYM(g_lx.wl_client, wl_subcompositor_iface, "wl_subcompositor_interface");
	SYM(g_lx.wl_client, wl_surface_iface, "wl_surface_interface");
	SYM(g_lx.wl_client, wl_subsurface_iface, "wl_subsurface_interface");
	SYM(g_lx.wl_client, wl_region_iface, "wl_region_interface");
	SYM(g_lx.wl_client, wl_seat_iface, "wl_seat_interface");
	SYM(g_lx.wl_client, wl_pointer_iface, "wl_pointer_interface");
	SYM(g_lx.wl_client, wl_shm_iface, "wl_shm_interface");
	SYM(g_lx.wl_cursor, wl_cursor_theme_load, "wl_cursor_theme_load");
	SYM(g_lx.wl_cursor, wl_cursor_theme_destroy, "wl_cursor_theme_destroy");
	SYM(g_lx.wl_cursor, wl_cursor_theme_get_cursor, "wl_cursor_theme_get_cursor");
	SYM(g_lx.wl_cursor, wl_cursor_image_get_buffer, "wl_cursor_image_get_buffer");
#undef PSYM
#undef SYM
}

/* -------------------------------------------------------------------------
   Process-wide shared Vulkan 1.0 Instance & Device setup
   ------------------------------------------------------------------------- */

static bool lx_is_wayland (void);

static bool
lx_ensure_vulkan (void)
{
	lx_ensure_libs();
	pthread_mutex_lock(&g_vk_mu);
	if (g_vk.attempted) {
		bool ok = g_vk.ready;
		pthread_mutex_unlock(&g_vk_mu);
		return ok;
	}
	g_vk.attempted = true;
	PFN_vkGetInstanceProcAddr gipa = g_lx.vkGetInstanceProcAddr;
	if (!gipa) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}
	PFN_vkEnumerateInstanceExtensionProperties enum_inst_ext =
		(PFN_vkEnumerateInstanceExtensionProperties)
		gipa(NULL, "vkEnumerateInstanceExtensionProperties");
	PFN_vkCreateInstance create_inst =
		(PFN_vkCreateInstance) gipa(NULL, "vkCreateInstance");
	if (!enum_inst_ext || !create_inst) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	uint32_t ext_cnt = 0;
	enum_inst_ext(NULL, &ext_cnt, NULL);
	bool has_surface = false, has_xlib = false, has_wayland = false;
	if (ext_cnt > 0) {
		VkExtensionProperties *exts = calloc(ext_cnt, sizeof *exts);
		if (exts && enum_inst_ext(NULL, &ext_cnt, exts) == VK_SUCCESS) {
			for (uint32_t i = 0; i < ext_cnt; i++) {
				if (strcmp(exts[i].extensionName, "VK_KHR_surface") == 0)
					has_surface = true;
				else if (strcmp(exts[i].extensionName, "VK_KHR_xlib_surface") == 0)
					has_xlib = true;
				else if (strcmp(exts[i].extensionName, "VK_KHR_wayland_surface") == 0)
					has_wayland = true;
			}
		}
		free(exts);
	}
	if (!has_surface || (!has_xlib && !has_wayland)) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	const char *req_exts[3];
	uint32_t nreq = 0;
	req_exts[nreq++] = "VK_KHR_surface";
	if (has_xlib)    req_exts[nreq++] = "VK_KHR_xlib_surface";
	if (has_wayland) req_exts[nreq++] = "VK_KHR_wayland_surface";

	VkApplicationInfo app;
	memset(&app, 0, sizeof app);
	app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
	app.pApplicationName = "egfx";
	app.applicationVersion = VK_MAKE_VERSION(1, 0, 0);
	app.pEngineName = "egfx";
	app.engineVersion = VK_MAKE_VERSION(1, 0, 0);
	app.apiVersion = VK_MAKE_VERSION(1, 0, 0);

	VkInstanceCreateInfo ici;
	memset(&ici, 0, sizeof ici);
	ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
	ici.pApplicationInfo = &app;
	ici.enabledExtensionCount = nreq;
	ici.ppEnabledExtensionNames = req_exts;

	VkInstance inst = NULL;
	if (create_inst(&ici, NULL, &inst) != VK_SUCCESS || !inst) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	PFN_vkDestroyInstance destroy_inst =
		(PFN_vkDestroyInstance) gipa(inst, "vkDestroyInstance");
	PFN_vkEnumeratePhysicalDevices enum_pdevs =
		(PFN_vkEnumeratePhysicalDevices) gipa(inst, "vkEnumeratePhysicalDevices");
	PFN_vkGetPhysicalDeviceProperties get_props =
		(PFN_vkGetPhysicalDeviceProperties) gipa(inst, "vkGetPhysicalDeviceProperties");
	PFN_vkGetPhysicalDeviceQueueFamilyProperties get_qprops =
		(PFN_vkGetPhysicalDeviceQueueFamilyProperties)
		gipa(inst, "vkGetPhysicalDeviceQueueFamilyProperties");
	PFN_vkEnumerateDeviceExtensionProperties enum_dev_ext =
		(PFN_vkEnumerateDeviceExtensionProperties)
		gipa(inst, "vkEnumerateDeviceExtensionProperties");
	PFN_vkCreateDevice create_dev =
		(PFN_vkCreateDevice) gipa(inst, "vkCreateDevice");
	PFN_vkGetDeviceProcAddr gdpa =
		(PFN_vkGetDeviceProcAddr) gipa(inst, "vkGetDeviceProcAddr");
	PFN_vkGetDeviceQueue get_queue =
		(PFN_vkGetDeviceQueue) gipa(inst, "vkGetDeviceQueue");
	PFN_vkGetPhysicalDeviceXlibPresentationSupportKHR get_xlib_present =
		has_xlib ? (PFN_vkGetPhysicalDeviceXlibPresentationSupportKHR)
		gipa(inst, "vkGetPhysicalDeviceXlibPresentationSupportKHR") : NULL;

	if (!enum_pdevs || !get_props || !get_qprops || !enum_dev_ext
	    || !create_dev || !gdpa || !get_queue) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	uint32_t npdev = 0;
	enum_pdevs(inst, &npdev, NULL);
	if (npdev == 0) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}
	VkPhysicalDevice *pdevs = calloc(npdev, sizeof *pdevs);
	if (!pdevs || enum_pdevs(inst, &npdev, pdevs) != VK_SUCCESS) {
		free(pdevs);
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	Display *probe_dpy = NULL;
	unsigned long probe_visid = 0;
	int probe_depth = 0;
	XVisual *probe_vis = NULL;
	Window probe_win = 0;
	Colormap probe_cmap = 0;
	VkSurfaceKHR probe_surf = VK_NULL_HANDLE;
	PFN_vkCreateXlibSurfaceKHR create_xlib_surf =
		has_xlib ? (PFN_vkCreateXlibSurfaceKHR) gipa(inst, "vkCreateXlibSurfaceKHR") : NULL;
	PFN_vkDestroySurfaceKHR destroy_surf =
		(PFN_vkDestroySurfaceKHR) gipa(inst, "vkDestroySurfaceKHR");
	PFN_vkGetPhysicalDeviceSurfaceSupportKHR get_surf_sup =
		(PFN_vkGetPhysicalDeviceSurfaceSupportKHR)
		gipa(inst, "vkGetPhysicalDeviceSurfaceSupportKHR");
	PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR get_surf_caps =
		(PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR)
		gipa(inst, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");
	PFN_vkGetPhysicalDeviceSurfaceFormatsKHR get_surf_fmts =
		(PFN_vkGetPhysicalDeviceSurfaceFormatsKHR)
		gipa(inst, "vkGetPhysicalDeviceSurfaceFormatsKHR");

	if (!lx_is_wayland() && get_xlib_present && g_lx.XOpenDisplay
	    && g_lx.XDefaultScreen && g_lx.XDefaultVisual && getenv("DISPLAY")) {
		probe_dpy = g_lx.XOpenDisplay(NULL);
		if (probe_dpy) {
			lx_register_dpy(probe_dpy);
			int pscr = g_lx.XDefaultScreen(probe_dpy);
			XVisualInfo pvi;
			memset(&pvi, 0, sizeof pvi);
			if (g_lx.XMatchVisualInfo
			    && g_lx.XMatchVisualInfo(probe_dpy, pscr, 32, LX_TRUE_COLOR, &pvi)) {
				probe_visid = pvi.visualid;
				probe_depth = pvi.depth;
				probe_vis = pvi.visual;
			} else {
				XVisual *pv = g_lx.XDefaultVisual(probe_dpy, pscr);
				if (pv) {
					probe_visid = pv->visualid;
					probe_vis = pv;
					probe_depth = g_lx.XDefaultDepth ? g_lx.XDefaultDepth(probe_dpy, pscr) : 24;
				}
			}
			/* Create a 2x2 unmapped probe surface so we test actual X11 swapchain
			   creation: hardware ICDs (anv/radv) report Xlib visual support even on
			   DRI3-less software X servers (Xvfb, VNC, XRDP, SSH -X) where only
			   software ICDs (Mesa lavapipe over MIT-SHM) can create swapchains. */
			if (probe_vis && probe_depth > 0 && create_xlib_surf && destroy_surf
			    && g_lx.XRootWindow && g_lx.XCreateColormap && g_lx.XCreateWindow) {
				Window proot = g_lx.XRootWindow(probe_dpy, pscr);
				probe_cmap = g_lx.XCreateColormap(probe_dpy, proot, probe_vis, LX_ALLOC_NONE);
				XSetWindowAttributes swa;
				memset(&swa, 0, sizeof swa);
				swa.background_pixmap = LX_NONE;
				swa.border_pixel = 0;
				swa.colormap = probe_cmap;
				probe_win = g_lx.XCreateWindow(
					probe_dpy, proot, 0, 0, 2, 2, 0, probe_depth, LX_INPUT_OUTPUT,
					probe_vis, LX_CW_BACK_PIXMAP | LX_CW_BORDER_PIX | LX_CW_COLORMAP, &swa);
				if (probe_win) {
					if (g_lx.XFlush) g_lx.XFlush(probe_dpy);
					VkXlibSurfaceCreateInfoKHR xsci;
					memset(&xsci, 0, sizeof xsci);
					xsci.sType = VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR;
					xsci.dpy = probe_dpy;
					xsci.window = probe_win;
					if (create_xlib_surf(inst, &xsci, NULL, &probe_surf) != VK_SUCCESS)
						probe_surf = VK_NULL_HANDLE;
				}
			}
		}
	}

	typedef struct {
		VkPhysicalDevice pd;
		uint32_t qfam;
		int score;
	} lx_vk_cand_t;
	lx_vk_cand_t *cands = calloc(npdev, sizeof *cands);
	uint32_t ncand = 0;

	for (uint32_t i = 0; cands && i < npdev; i++) {
		/* Must support VK_KHR_swapchain. */
		uint32_t dext_cnt = 0;
		enum_dev_ext(pdevs[i], NULL, &dext_cnt, NULL);
		bool has_sc = false;
		if (dext_cnt > 0) {
			VkExtensionProperties *dexts = calloc(dext_cnt, sizeof *dexts);
			if (dexts && enum_dev_ext(pdevs[i], NULL, &dext_cnt, dexts) == VK_SUCCESS) {
				for (uint32_t j = 0; j < dext_cnt; j++) {
					if (strcmp(dexts[j].extensionName, "VK_KHR_swapchain") == 0) {
						has_sc = true;
						break;
					}
				}
			}
			free(dexts);
		}
		if (!has_sc)
			continue;

		/* Must have a graphics queue family; prefer one with X11 present support. */
		uint32_t qcnt = 0;
		get_qprops(pdevs[i], &qcnt, NULL);
		if (qcnt == 0)
			continue;
		VkQueueFamilyProperties *qprops = calloc(qcnt, sizeof *qprops);
		int qfam = -1;
		bool q_can_present = false;
		if (qprops) {
			get_qprops(pdevs[i], &qcnt, qprops);
			for (uint32_t q = 0; q < qcnt; q++) {
				if ((qprops[q].queueFlags & VK_QUEUE_GRAPHICS_BIT)
				    && qprops[q].queueCount > 0) {
					bool pres = (probe_dpy && probe_visid && get_xlib_present)
						? (get_xlib_present(pdevs[i], q, probe_dpy, probe_visid) == VK_TRUE)
						: false;
					if (pres && probe_surf && get_surf_sup) {
						VkBool32 ssup = VK_FALSE;
						if (get_surf_sup(pdevs[i], q, probe_surf, &ssup) != VK_SUCCESS || !ssup)
							pres = false;
					}
					if (qfam < 0 || (pres && !q_can_present)) {
						qfam = (int) q;
						q_can_present = pres;
					}
					if (q_can_present)
						break;
				}
			}
			free(qprops);
		}
		if (qfam < 0)
			continue;

		VkPhysicalDeviceProperties props;
		memset(&props, 0, sizeof props);
		get_props(pdevs[i], &props);
		/* Prefer Integrated GPU over Discrete GPU for editor UI overlays
		   to avoid waking dGPU on hybrid laptops and stay on compositor GPU. */
		int score = 100;
		switch (props.deviceType) {
		case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: score = 1000; break;
		case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU:   score = 500;  break;
		case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU:    score = 200;  break;
		case VK_PHYSICAL_DEVICE_TYPE_CPU:            score = 50;   break;
		default:                                     score = 100;  break;
		}
		if (q_can_present)
			score += 2000;
		cands[ncand].pd = pdevs[i];
		cands[ncand].qfam = (uint32_t) qfam;
		cands[ncand].score = score;
		ncand++;
	}

	/* Sort candidates descending by score. */
	for (uint32_t i = 1; i < ncand; i++) {
		lx_vk_cand_t cur = cands[i];
		uint32_t j = i;
		while (j > 0 && cands[j - 1].score < cur.score) {
			cands[j] = cands[j - 1];
			j--;
		}
		cands[j] = cur;
	}

	VkPhysicalDevice best_pd = NULL;
	uint32_t best_qfam = 0;
	VkDevice dev = NULL;
	VkQueue queue = NULL;
	static const char *const dev_exts[] = { "VK_KHR_swapchain" };

	for (uint32_t i = 0; i < ncand; i++) {
		float qprio = 1.0f;
		VkDeviceQueueCreateInfo dqci;
		memset(&dqci, 0, sizeof dqci);
		dqci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
		dqci.queueFamilyIndex = cands[i].qfam;
		dqci.queueCount = 1;
		dqci.pQueuePriorities = &qprio;

		VkDeviceCreateInfo dci;
		memset(&dci, 0, sizeof dci);
		dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
		dci.queueCreateInfoCount = 1;
		dci.pQueueCreateInfos = &dqci;
		dci.enabledExtensionCount = 1;
		dci.ppEnabledExtensionNames = dev_exts;

		VkDevice cand_dev = NULL;
		if (create_dev(cands[i].pd, &dci, NULL, &cand_dev) != VK_SUCCESS || !cand_dev)
			continue;
		PFN_vkDestroyDevice destroy_dev =
			(PFN_vkDestroyDevice) gdpa(cand_dev, "vkDestroyDevice");
		VkQueue cand_q = NULL;
		get_queue(cand_dev, cands[i].qfam, 0, &cand_q);
		if (!cand_q) {
			if (destroy_dev) destroy_dev(cand_dev, NULL);
			continue;
		}

		if (probe_surf && get_surf_sup && get_surf_caps && get_surf_fmts) {
			bool sc_ok = false;
			VkBool32 ssup = VK_FALSE;
			VkSurfaceCapabilitiesKHR caps;
			memset(&caps, 0, sizeof caps);
			PFN_vkCreateSwapchainKHR c_sc =
				(PFN_vkCreateSwapchainKHR) gdpa(cand_dev, "vkCreateSwapchainKHR");
			PFN_vkDestroySwapchainKHR d_sc =
				(PFN_vkDestroySwapchainKHR) gdpa(cand_dev, "vkDestroySwapchainKHR");
			if (c_sc && d_sc
			    && get_surf_sup(cands[i].pd, cands[i].qfam, probe_surf, &ssup) == VK_SUCCESS
			    && ssup
			    && get_surf_caps(cands[i].pd, probe_surf, &caps) == VK_SUCCESS) {
				uint32_t nfmt = 0;
				VkFormat fmt = VK_FORMAT_B8G8R8A8_UNORM;
				VkColorSpaceKHR cs = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;
				if (get_surf_fmts(cands[i].pd, probe_surf, &nfmt, NULL) == VK_SUCCESS
				    && nfmt > 0) {
					VkSurfaceFormatKHR *fmts = calloc(nfmt, sizeof *fmts);
					if (fmts && get_surf_fmts(cands[i].pd, probe_surf, &nfmt, fmts) == VK_SUCCESS
					    && fmts[0].format != VK_FORMAT_UNDEFINED) {
						fmt = fmts[0].format;
						cs = fmts[0].colorSpace;
					}
					free(fmts);
				}
				uint32_t ew = (caps.currentExtent.width != 0xFFFFFFFFu
				               && caps.currentExtent.width > 0)
					? caps.currentExtent.width : 2u;
				uint32_t eh = (caps.currentExtent.height != 0xFFFFFFFFu
				               && caps.currentExtent.height > 0)
					? caps.currentExtent.height : 2u;
				if (ew < caps.minImageExtent.width)  ew = caps.minImageExtent.width;
				if (eh < caps.minImageExtent.height) eh = caps.minImageExtent.height;
				uint32_t icnt = caps.minImageCount < 2u ? 2u : caps.minImageCount;
				if (caps.maxImageCount > 0 && icnt > caps.maxImageCount)
					icnt = caps.maxImageCount;
				VkFlags calpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
				if (!(caps.supportedCompositeAlpha & calpha) && caps.supportedCompositeAlpha) {
					calpha = caps.supportedCompositeAlpha
						& (uint32_t) (-(int32_t) caps.supportedCompositeAlpha);
				}
				VkSwapchainCreateInfoKHR scci;
				memset(&scci, 0, sizeof scci);
				scci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
				scci.surface = probe_surf;
				scci.minImageCount = icnt;
				scci.imageFormat = fmt;
				scci.imageColorSpace = cs;
				scci.imageExtent.width = ew;
				scci.imageExtent.height = eh;
				scci.imageArrayLayers = 1;
				scci.imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
				scci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
				scci.preTransform = caps.currentTransform;
				scci.compositeAlpha = calpha;
				scci.presentMode = VK_PRESENT_MODE_FIFO_KHR;
				scci.clipped = VK_TRUE;
				VkSwapchainKHR test_sc = VK_NULL_HANDLE;
				if (c_sc(cand_dev, &scci, NULL, &test_sc) == VK_SUCCESS && test_sc) {
					d_sc(cand_dev, test_sc, NULL);
					sc_ok = true;
				}
			}
			if (!sc_ok) {
				if (destroy_dev) destroy_dev(cand_dev, NULL);
				continue;
			}
		}

		best_pd = cands[i].pd;
		best_qfam = cands[i].qfam;
		dev = cand_dev;
		queue = cand_q;
		break;
	}

	if (probe_surf && destroy_surf)
		destroy_surf(inst, probe_surf, NULL);
	if (probe_dpy) {
		if (probe_win && g_lx.XDestroyWindow)
			g_lx.XDestroyWindow(probe_dpy, probe_win);
		if (probe_cmap && g_lx.XFreeColormap)
			g_lx.XFreeColormap(probe_dpy, probe_cmap);
		if (g_lx.XFlush)
			g_lx.XFlush(probe_dpy);
		lx_unregister_dpy(probe_dpy);
		g_lx.XCloseDisplay(probe_dpy);
	}
	free(cands);
	free(pdevs);

	if (!best_pd || !dev || !queue) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	g_vk.instance = inst;
	g_vk.phys_dev = best_pd;
	g_vk.device = dev;
	g_vk.queue = queue;
	g_vk.qfam = best_qfam;
	g_vk.has_xlib = has_xlib;
	g_vk.has_wayland = has_wayland;
	g_vk.vkGetInstanceProcAddr = gipa;
	g_vk.vkGetDeviceProcAddr = gdpa;
	g_vk.vkCreateXlibSurfaceKHR =
		(PFN_vkCreateXlibSurfaceKHR) gipa(inst, "vkCreateXlibSurfaceKHR");
	g_vk.vkCreateWaylandSurfaceKHR =
		(PFN_vkCreateWaylandSurfaceKHR) gipa(inst, "vkCreateWaylandSurfaceKHR");
	g_vk.vkDestroySurfaceKHR =
		(PFN_vkDestroySurfaceKHR) gipa(inst, "vkDestroySurfaceKHR");
	g_vk.vkGetPhysicalDeviceSurfaceSupportKHR =
		(PFN_vkGetPhysicalDeviceSurfaceSupportKHR)
		gipa(inst, "vkGetPhysicalDeviceSurfaceSupportKHR");
	g_vk.ready = true;
	pthread_mutex_unlock(&g_vk_mu);
	return true;
}

/* -------------------------------------------------------------------------
   Wayland client marshalling helpers
   ------------------------------------------------------------------------- */

static uint32_t
lx_wl_ver (struct wl_proxy *p)
{
	return (p && g_lx.wl_proxy_get_version) ? g_lx.wl_proxy_get_version(p) : 1u;
}

static struct wl_proxy *
lx_wl_bind (struct wl_proxy *reg, const struct wl_interface *iface,
            uint32_t ver, uint32_t name, const char *iface_name)
{
	if (g_lx.wl_proxy_marshal_flags) {
		return g_lx.wl_proxy_marshal_flags(
			reg, 0, iface, ver, 0, name, iface_name, ver, NULL);
	}
	if (g_lx.wl_proxy_marshal_constructor_versioned) {
		return g_lx.wl_proxy_marshal_constructor_versioned(
			reg, 0, iface, ver, name, iface_name, ver, NULL);
	}
	return NULL;
}

static struct wl_proxy *
lx_wl_new_proxy0 (struct wl_proxy *p, uint32_t opcode, const struct wl_interface *iface)
{
	if (g_lx.wl_proxy_marshal_flags)
		return g_lx.wl_proxy_marshal_flags(p, opcode, iface, lx_wl_ver(p), 0, NULL);
	if (g_lx.wl_proxy_marshal_constructor)
		return g_lx.wl_proxy_marshal_constructor(p, opcode, iface, NULL);
	return NULL;
}

static struct wl_proxy *
lx_wl_get_subsurface (struct wl_proxy *subcomp, struct wl_proxy *surf,
                      struct wl_proxy *parent)
{
	if (g_lx.wl_proxy_marshal_flags) {
		return g_lx.wl_proxy_marshal_flags(
			subcomp, 1, g_lx.wl_subsurface_iface,
			lx_wl_ver(subcomp), 0, NULL, surf, parent);
	}
	if (g_lx.wl_proxy_marshal_constructor) {
		return g_lx.wl_proxy_marshal_constructor(
			subcomp, 1, g_lx.wl_subsurface_iface, NULL, surf, parent);
	}
	return NULL;
}

static void
lx_wl_void0 (struct wl_proxy *p, uint32_t opcode)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(p, opcode, NULL, lx_wl_ver(p), 0);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(p, opcode);
}

static void
lx_wl_destroy_req (struct wl_proxy *p, uint32_t opcode)
{
	if (!p)
		return;
	if (g_lx.wl_proxy_marshal_flags) {
		g_lx.wl_proxy_marshal_flags(
			p, opcode, NULL, lx_wl_ver(p), LX_WL_MARSHAL_FLAG_DESTROY);
		return;
	}
	if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(p, opcode);
	if (g_lx.wl_proxy_destroy)
		g_lx.wl_proxy_destroy(p);
}

static void
lx_wl_set_input_region (struct wl_proxy *surf, struct wl_proxy *rgn)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 5, NULL, lx_wl_ver(surf), 0, rgn);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 5, rgn);
}

static void
lx_wl_attach (struct wl_proxy *surf, void *buf, int32_t x, int32_t y)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 1, NULL, lx_wl_ver(surf), 0, buf, x, y);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 1, buf, x, y);
}

static void
lx_wl_set_buffer_scale (struct wl_proxy *surf, int32_t scale)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 8, NULL, lx_wl_ver(surf), 0, scale);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 8, scale);
}

static void
lx_wl_set_position (struct wl_proxy *subsurf, int32_t x, int32_t y)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(subsurf, 1, NULL, lx_wl_ver(subsurf), 0, x, y);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(subsurf, 1, x, y);
}

static void
lx_wl_subsurface_place_above (struct wl_proxy *subsurf, struct wl_proxy *sibling)
{
	if (!subsurf || !sibling)
		return;
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(subsurf, 2, NULL, lx_wl_ver(subsurf), 0, sibling);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(subsurf, 2, sibling);
}

static void
lx_wl_region_add (struct wl_proxy *rgn, int32_t x, int32_t y, int32_t w, int32_t h)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(rgn, 1, NULL, lx_wl_ver(rgn), 0, x, y, w, h);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(rgn, 1, x, y, w, h);
}

static void
lx_wl_region_subtract (struct wl_proxy *rgn, int32_t x, int32_t y, int32_t w, int32_t h)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(rgn, 2, NULL, lx_wl_ver(rgn), 0, x, y, w, h);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(rgn, 2, x, y, w, h);
}

static void
lx_wl_surface_damage (struct wl_proxy *surf, int32_t x, int32_t y, int32_t w, int32_t h)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 2, NULL, lx_wl_ver(surf), 0, x, y, w, h);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 2, x, y, w, h);
}

static void
lx_wl_pointer_set_cursor (struct wl_proxy *ptr, uint32_t serial,
                          struct wl_proxy *surf, int32_t hx, int32_t hy)
{
	if (!ptr)
		return;
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(ptr, 0, NULL, lx_wl_ver(ptr), 0, serial, surf, hx, hy);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(ptr, 0, serial, surf, hx, hy);
}

/* Minimal inline protocol descriptors for wp_cursor_shape_v1 (zero -dev headers). */
static const struct wl_interface *lx_wp_cs_types_null[2] = { NULL, NULL };
static const struct wl_message lx_wp_cs_dev_reqs[2] = {
	{ "destroy", "", lx_wp_cs_types_null },
	{ "set_shape", "uu", lx_wp_cs_types_null },
};
static const struct wl_interface lx_wp_cursor_shape_device_v1_iface = {
	"wp_cursor_shape_device_v1", 1, 2, lx_wp_cs_dev_reqs, 0, NULL
};
static const struct wl_interface *lx_wp_cs_mgr_get_ptr_types[2] = {
	&lx_wp_cursor_shape_device_v1_iface, NULL
};
static const struct wl_message lx_wp_cs_mgr_reqs[3] = {
	{ "destroy", "", lx_wp_cs_types_null },
	{ "get_pointer", "no", lx_wp_cs_mgr_get_ptr_types },
	{ "get_tablet_tool_v2", "no", lx_wp_cs_types_null },
};
static const struct wl_interface lx_wp_cursor_shape_manager_v1_iface = {
	"wp_cursor_shape_manager_v1", 1, 3, lx_wp_cs_mgr_reqs, 0, NULL
};

static struct wl_proxy *
lx_wl_cursor_shape_get_pointer (struct wl_proxy *mgr, struct wl_proxy *ptr)
{
	if (!mgr || !ptr)
		return NULL;
	lx_wp_cs_mgr_get_ptr_types[1] = g_lx.wl_pointer_iface;
	if (g_lx.wl_proxy_marshal_flags)
		return g_lx.wl_proxy_marshal_flags(
			mgr, 1, &lx_wp_cursor_shape_device_v1_iface,
			lx_wl_ver(mgr), 0, NULL, ptr);
	if (g_lx.wl_proxy_marshal_constructor)
		return g_lx.wl_proxy_marshal_constructor(
			mgr, 1, &lx_wp_cursor_shape_device_v1_iface, NULL, ptr);
	return NULL;
}

static void
lx_wl_cursor_shape_set_shape (struct wl_proxy *dev, uint32_t serial, uint32_t shape)
{
	if (!dev)
		return;
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(dev, 1, NULL, lx_wl_ver(dev), 0, serial, shape);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(dev, 1, serial, shape);
}

static bool
lx_has_x11_vk (void)
{
	return g_lx.XOpenDisplay && g_lx.XCloseDisplay && g_lx.XCreateWindow
		&& g_lx.XDestroyWindow && g_lx.XMoveResizeWindow && g_lx.XMapWindow
		&& g_lx.XUnmapWindow && g_lx.XFlush
		&& lx_ensure_vulkan() && g_vk.has_xlib && g_vk.vkCreateXlibSurfaceKHR;
}

/* -------------------------------------------------------------------------
   GTK3 / GTK4 window discovery
   ------------------------------------------------------------------------- */

static const char *
lx_gtype_name (void *inst)
{
	if (!inst || !g_lx.g_type_name)
		return NULL;
	uintptr_t *klass = *(uintptr_t **) inst;
	return klass ? g_lx.g_type_name(klass[0]) : NULL;
}

static void *
lx_gtk_get_surface (void *gw)
{
	if (!gw)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gtk_native_get_surface ? g_lx.gtk_native_get_surface(gw) : NULL;
	return g_lx.gtk_widget_get_window ? g_lx.gtk_widget_get_window(gw) : NULL;
}

static void *
lx_gtk_surface_get_display (void *gs)
{
	if (!gs)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gdk_surface_get_display ? g_lx.gdk_surface_get_display(gs) : NULL;
	return g_lx.gdk_window_get_display ? g_lx.gdk_window_get_display(gs) : NULL;
}

static int
lx_gtk_surface_get_scale (void *gs)
{
	if (!gs)
		return 1;
	if (g_lx.is_gtk4)
		return g_lx.gdk_surface_get_scale_factor ? g_lx.gdk_surface_get_scale_factor(gs) : 1;
	return g_lx.gdk_window_get_scale_factor ? g_lx.gdk_window_get_scale_factor(gs) : 1;
}

static Window
lx_gtk_surface_get_xid (void *gs)
{
	if (!gs)
		return 0;
	if (g_lx.is_gtk4)
		return g_lx.gdk_x11_surface_get_xid ? (Window) g_lx.gdk_x11_surface_get_xid(gs) : 0;
	return g_lx.gdk_x11_window_get_xid ? (Window) g_lx.gdk_x11_window_get_xid(gs) : 0;
}

static struct wl_proxy *
lx_gtk_surface_get_wl_surface (void *gs)
{
	if (!gs)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gdk_wayland_surface_get_wl_surface ? g_lx.gdk_wayland_surface_get_wl_surface(gs) : NULL;
	return g_lx.gdk_wayland_window_get_wl_surface ? g_lx.gdk_wayland_window_get_wl_surface(gs) : NULL;
}

static void *lx_find_gtk_fixed (void *gtk_win);

static double
lx_score_gtk_win (void *w, const char *title_hint, double cw, double ch)
{
	int aw = 0, ah = 0;
	if (g_lx.is_gtk4) {
		aw = g_lx.gtk_widget_get_width ? g_lx.gtk_widget_get_width(w) : 0;
		ah = g_lx.gtk_widget_get_height ? g_lx.gtk_widget_get_height(w) : 0;
	} else {
		aw = g_lx.gtk_widget_get_allocated_width ? g_lx.gtk_widget_get_allocated_width(w) : 0;
		ah = g_lx.gtk_widget_get_allocated_height ? g_lx.gtk_widget_get_allocated_height(w) : 0;
	}
	double score = (cw > 0 && ch > 0) ? (fabs((double) aw - cw) + fabs((double) ah - ch)) : 0.0;
	/* Never let transient GtkDialog/tooltip/popup windows beat a real Emacs frame. */
	if (!g_lx.is_gtk4 && !lx_find_gtk_fixed(w))
		score += 100000.0;
	const char *wtn = lx_gtype_name(w);
	if (wtn && strstr(wtn, "Dialog") != NULL)
		score += 50000.0;
	if (title_hint && title_hint[0] && g_lx.gtk_window_get_title) {
		const char *t = g_lx.gtk_window_get_title(w);
		if (t && strcmp(t, title_hint) == 0) score -= 1000.0;
	}
	if (g_lx.gtk_window_is_active && g_lx.gtk_window_is_active(w))
		score -= 5.0;
	return score;
}

static void *
lx_find_gtk_win (const char *title_hint, double cw, double ch)
{
	if (g_lx.is_gtk4) {
		if (!g_lx.gtk_window_get_toplevels || !g_lx.g_list_model_get_n_items
		    || !g_lx.g_list_model_get_item)
			return NULL;
		void *model = g_lx.gtk_window_get_toplevels();
		if (!model)
			return NULL;
		unsigned int n = g_lx.g_list_model_get_n_items(model);
		void *best = NULL;
		double best_score = 1e18;
		for (unsigned int i = 0; i < n; i++) {
			void *w = g_lx.g_list_model_get_item(model, i);
			if (!w)
				continue;
			bool usable = (!g_lx.gtk_widget_get_visible || g_lx.gtk_widget_get_visible(w))
				&& lx_gtk_get_surface(w) != NULL;
			if (usable) {
				double score = lx_score_gtk_win(w, title_hint, cw, ch);
				if (score < best_score) {
					best_score = score;
					best = w;
				}
			}
			if (g_lx.g_object_unref)
				g_lx.g_object_unref(w);
		}
		return best;
	}
	if (!g_lx.gtk_window_list_toplevels || !g_lx.g_list_free)
		return NULL;
	GList *list = g_lx.gtk_window_list_toplevels();
	void *best = NULL;
	double best_score = 1e18;
	for (GList *it = list; it; it = it->next) {
		void *w = it->data;
		if (!w) continue;
		if (g_lx.gtk_widget_get_visible && !g_lx.gtk_widget_get_visible(w)) continue;
		if (!lx_gtk_get_surface(w)) continue;
		double score = lx_score_gtk_win(w, title_hint, cw, ch);
		if (score < best_score) { best_score = score; best = w; }
	}
	if (list) g_lx.g_list_free(list);
	return best;
}

static bool
lx_is_wayland (void)
{
	if (!g_lx.gdk_wayland_display_get_wl_display || !g_lx.wl_client)
		return false;
	void *gw = lx_find_gtk_win(NULL, 0, 0);
	void *gs = lx_gtk_get_surface(gw);
	const char *tn = lx_gtype_name(gs);
	return tn && strstr(tn, "Wayland") != NULL;
}

static void *
lx_find_gtk_fixed_rec (void *widget, int depth, void **fallback_fixed)
{
	if (!widget || depth > 8)
		return NULL;
	const char *tn = lx_gtype_name(widget);
	if (tn) {
		if (strcmp(tn, "EmacsFixed") == 0)
			return widget;
		if (strcmp(tn, "GtkFixed") == 0 && !*fallback_fixed)
			*fallback_fixed = widget;
	}
	if (!g_lx.gtk_container_get_type || !g_lx.g_type_check_instance_is_a
	    || !g_lx.gtk_container_get_children || !g_lx.g_list_free)
		return NULL;
	if (!g_lx.g_type_check_instance_is_a(widget, g_lx.gtk_container_get_type()))
		return NULL;
	GList *kids = g_lx.gtk_container_get_children(widget);
	void *found = NULL;
	for (GList *it = kids; it && !found; it = it->next)
		found = lx_find_gtk_fixed_rec(it->data, depth + 1, fallback_fixed);
	if (kids)
		g_lx.g_list_free(kids);
	return found;
}

static void *
lx_find_gtk_fixed (void *gtk_win)
{
	void *fallback = NULL;
	void *exact = lx_find_gtk_fixed_rec(gtk_win, 0, &fallback);
	return exact ? exact : fallback;
}

typedef struct {
	bool (*fn)(void *);
	void *ctx;
	bool started;
	bool done;
	bool ok;
	bool cancelled;
	int refcount;
} lx_gpu_op_t;

typedef struct {
	int w, h;
	uint8_t *buf;
	bool done;
	bool ok;
	bool cancelled;
	int refcount;
} lx_grab_op_t;

struct egfx_host {
	egfx_surface_t *surf;
	bool wayland;
	bool native_container;

	/* GTK3 native child-widget container (PGTK Wayland / X11-GTK3) */
	void *gtk_win;
	void *top_gtk_win; /* Top-level Emacs GtkWindow owning OS IME focus */
	unsigned long gtk_win_destroy_id;
	void *gtk_parent_fixed;
	void *gtk_frame; /* GtkEventBox (HAS_WINDOW) isolating child allocation at (0,0) */
	void *gtk_box;
	int gtk_x, gtk_y, gtk_w, gtk_h, gtk_scale;
	int gtk_z_index;
	bool gtk_has_z;
	bool gtk_shaped;
	unsigned int gtk_remap_idle_id;
	bool gtk_remap_nudge;

	/* X11 dual-window clipping container */
	Display *xdpy;
	Window x_parent;
	Window x_clip;
	Window x_win;
	Colormap x_cmap;
	XID x_cursor;
	int want_cursor_kind;
	int cur_cursor_kind;
	bool x_mapped;

	/* Wayland subsurface */
	struct wl_display *wl_dpy;
	struct wl_proxy *wl_comp;
	struct wl_proxy *wl_subcomp;
	struct wl_proxy *wl_parent;
	struct wl_proxy *wl_surf;
	struct wl_proxy *wl_subsurf;
	int wl_scale;
	uint32_t wl_compositor_version;
	uint64_t wl_seq;
	double wl_sub_ox, wl_sub_oy;
	int32_t last_wl_lw, last_wl_lh;
	struct wl_proxy *last_wl_parent;
	int last_wl_eff_z;
	double last_right_hit_inset;

	/* Vulkan WSI surface */
	VkSurfaceKHR vk_surface;

	pthread_t thread;
	pthread_mutex_t mu;
	pthread_mutex_t op_mu;
	pthread_cond_t cv;
	pthread_cond_t done_cv;
	int wake_fd;
	bool thread_started, init_done, init_ok;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int dirty;

	bool geom_dirty, want_vis;
	Window want_x_parent;
	int want_cx, want_cy, want_cw, want_ch;
	int want_rx, want_ry, want_w, want_h;
	int want_scale;
	egfx_pointer_mode_t want_pointer_mode;
	egfx_keyboard_mode_t want_keyboard_mode;
	egfx_pacing_t want_pacing;
	double want_fps;
	double want_corner_radius;
	double want_right_hit_inset;
	int want_hole_count;
	egfx_rect_t want_holes[EGFX_MAX_HOLES];
	egfx_click_tracker_t x11_click_tracker;

	/* Main-thread configure cache to skip redundant X11/Wayland/render wakeups */
	bool has_last_cfg;
	bool last_vis;
	Window last_x_parent;
	int last_cx, last_cy, last_cw, last_ch;
	int last_rx, last_ry, last_w, last_h;
	int last_scale;
	int32_t last_wl_x, last_wl_y;
	egfx_pointer_mode_t last_pointer_mode;
	egfx_keyboard_mode_t last_keyboard_mode;
	egfx_pacing_t last_pacing;
	double last_fps;
	double last_corner_radius;
	int last_hole_count;
	egfx_rect_t last_holes[EGFX_MAX_HOLES];

	lx_gpu_op_t *pending_gpu_op;
	lx_grab_op_t *pending_grab_op;
	egfx_host_fsm_t fsm;
};

static void
lx_wake_thread (egfx_host_t *h)
{
	if (!h)
		return;
	if (h->wake_fd >= 0) {
		uint64_t one = 1;
		ssize_t r = write(h->wake_fd, &one, sizeof one);
		(void) r;
	}
	pthread_cond_signal(&h->cv);
}

static void
lx_wl_reg_global (void *data, struct wl_proxy *reg, uint32_t name,
                  const char *iface, uint32_t ver)
{
	egfx_host_t *h = (egfx_host_t *) data;
	if (strcmp(iface, "wl_compositor") == 0 && !h->wl_comp) {
		uint32_t v = ver >= 4 ? 4 : ver;
		h->wl_compositor_version = v;
		h->wl_comp = lx_wl_bind(reg, g_lx.wl_compositor_iface, v, name, iface);
	} else if (strcmp(iface, "wl_subcompositor") == 0 && !h->wl_subcomp) {
		h->wl_subcomp = lx_wl_bind(reg, g_lx.wl_subcompositor_iface, 1, name, iface);
	}
}

static void
lx_wl_reg_remove (void *data, struct wl_proxy *reg, uint32_t name)
{ (void) data; (void) reg; (void) name; }

/* -------------------------------------------------------------------------
   Wayland shared input (wl_seat/wl_pointer), cursor shape, host registry,
   and subsurface z-order management (all on GDK/Emacs main thread)
   ------------------------------------------------------------------------- */

#define LX_WL_MAX_HOSTS 128

typedef struct {
	bool initialized;
	bool ready;
	struct wl_display *dpy;
	struct wl_proxy *comp;
	uint32_t comp_ver;
	struct wl_proxy *seat;
	uint32_t seat_ver;
	struct wl_proxy *pointer;
	struct wl_proxy *shm;
	struct wl_proxy *cursor_mgr;
	struct wl_proxy *cursor_dev;
	struct wl_proxy *cursor_surf;
	void *cursor_theme;
	int cursor_theme_scale;
	egfx_host_t *focus_host;
	uint32_t enter_serial;
	double last_sx, last_sy;
	bool wheel_pending;
	bool wheel_has_v120_x, wheel_has_v120_y;
	uint32_t wheel_axis_source;
	double wheel_dx, wheel_dy;
	uint32_t pressed_button;
	uint32_t last_click_btn;
	uint32_t last_click_time;
	double last_click_x, last_click_y;
	uint32_t click_streak;
	uint64_t next_seq;
	int host_count;
	egfx_host_t *hosts[LX_WL_MAX_HOSTS];
} lx_wl_shared_t;

static lx_wl_shared_t g_wl;

static void
lx_wl_hosts_register (egfx_host_t *h)
{
	if (!h)
		return;
	for (int i = 0; i < g_wl.host_count; i++) {
		if (g_wl.hosts[i] == h)
			return;
	}
	if (g_wl.host_count < LX_WL_MAX_HOSTS) {
		h->wl_seq = ++g_wl.next_seq;
		g_wl.hosts[g_wl.host_count++] = h;
	}
}

static void
lx_wl_hosts_unregister (egfx_host_t *h)
{
	if (!h)
		return;
	if (g_wl.focus_host == h) {
		g_wl.focus_host = NULL;
		g_wl.wheel_pending = false;
	}
	for (int i = 0; i < g_wl.host_count; i++) {
		if (g_wl.hosts[i] == h) {
			g_wl.hosts[i] = g_wl.hosts[--g_wl.host_count];
			g_wl.hosts[g_wl.host_count] = NULL;
			break;
		}
	}
}

static egfx_host_t *
lx_wl_find_host_by_surf (struct wl_proxy *surf)
{
	if (!surf)
		return NULL;
	for (int i = 0; i < g_wl.host_count; i++) {
		egfx_host_t *h = g_wl.hosts[i];
		if (h && h->wl_surf == surf
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
			return h;
	}
	return NULL;
}

static uint32_t
lx_wl_current_mods (void)
{
	if (!g_lx.is_gtk4 && g_lx.gdk_display_get_default
	    && g_lx.gdk_keymap_get_for_display && g_lx.gdk_keymap_get_modifier_state) {
		void *gd = g_lx.gdk_display_get_default();
		void *km = gd ? g_lx.gdk_keymap_get_for_display(gd) : NULL;
		if (km) {
			unsigned int st = g_lx.gdk_keymap_get_modifier_state(km);
			uint32_t m = 0;
			if (st & (1u << 0)) m |= EGFX_MOD_SHIFT;
			if (st & (1u << 2)) m |= EGFX_MOD_CTRL;
			if (st & (1u << 3)) m |= EGFX_MOD_ALT;
			if (st & ((1u << 6) | (1u << 26))) m |= EGFX_MOD_SUPER;
			return m;
		}
	}
	return 0;
}

static void
lx_wl_apply_cursor (egfx_host_t *h, uint32_t serial)
{
	if (!h || !g_wl.pointer || !g_wl.dpy || serial == 0)
		return;
	int kind = 0;
	pthread_mutex_lock(&h->mu);
	kind = h->want_cursor_kind;
	h->cur_cursor_kind = kind;
	pthread_mutex_unlock(&h->mu);

	/* Fast path: wp_cursor_shape_v1 (Sway 1.9+, KWin, Hyprland, Mutter 45+). */
	if (g_wl.cursor_dev) {
		uint32_t shape = 1u; /* WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT */
		switch (kind) {
		case 1: shape = 9u;  break; /* pointer */
		case 2: shape = 11u; break; /* text */
		case 3: shape = 18u; break; /* ew_resize */
		case 4: shape = 19u; break; /* ns_resize */
		case 5: shape = 14u; break; /* move */
		default: shape = 1u; break;
		}
		lx_wl_cursor_shape_set_shape(g_wl.cursor_dev, serial, shape);
		g_lx.wl_display_flush(g_wl.dpy);
		return;
	}

	/* Fallback: libwayland-cursor + wl_shm (works on Sway 1.7 / older compositors). */
	if (!g_wl.shm || !g_wl.comp || !g_lx.wl_cursor_theme_load
	    || !g_lx.wl_cursor_theme_get_cursor || !g_lx.wl_cursor_image_get_buffer)
		return;
	int sc = h->last_scale > 0 ? h->last_scale : 1;
	if (!g_wl.cursor_theme || g_wl.cursor_theme_scale != sc) {
		if (g_wl.cursor_theme && g_lx.wl_cursor_theme_destroy)
			g_lx.wl_cursor_theme_destroy(g_wl.cursor_theme);
		const char *tname = getenv("XCURSOR_THEME");
		const char *tsize_s = getenv("XCURSOR_SIZE");
		int base_sz = (tsize_s && atoi(tsize_s) > 0) ? atoi(tsize_s) : 24;
		g_wl.cursor_theme = g_lx.wl_cursor_theme_load(
			(tname && tname[0]) ? tname : NULL, base_sz * sc, g_wl.shm);
		g_wl.cursor_theme_scale = sc;
	}
	if (!g_wl.cursor_theme)
		return;
	if (!g_wl.cursor_surf)
		g_wl.cursor_surf = lx_wl_new_proxy0(g_wl.comp, 0, g_lx.wl_surface_iface);
	if (!g_wl.cursor_surf)
		return;

	static const char *const names_def[]  = { "left_ptr", "default", NULL };
	static const char *const names_hand[] = { "pointer", "hand2", "hand1", "left_ptr", NULL };
	static const char *const names_text[] = { "xterm", "text", "ibeam", "left_ptr", NULL };
	static const char *const names_ew[]   = { "ew-resize", "sb_h_double_arrow", "col-resize", "left_ptr", NULL };
	static const char *const names_ns[]   = { "ns-resize", "sb_v_double_arrow", "row-resize", "left_ptr", NULL };
	static const char *const names_move[] = { "move", "fleur", "grabbing", "left_ptr", NULL };
	const char *const *cand = names_def;
	switch (kind) {
	case 1: cand = names_hand; break;
	case 2: cand = names_text; break;
	case 3: cand = names_ew;   break;
	case 4: cand = names_ns;   break;
	case 5: cand = names_move; break;
	default: cand = names_def; break;
	}
	struct wl_cursor *cur = NULL;
	for (int i = 0; cand[i] && !cur; i++)
		cur = g_lx.wl_cursor_theme_get_cursor(g_wl.cursor_theme, cand[i]);
	if (!cur || cur->image_count == 0 || !cur->images || !cur->images[0])
		return;
	struct wl_cursor_image *img = cur->images[0];
	struct wl_proxy *buf = g_lx.wl_cursor_image_get_buffer(img);
	if (!buf)
		return;
	lx_wl_attach(g_wl.cursor_surf, buf, 0, 0);
	if (g_wl.comp_ver >= 3)
		lx_wl_set_buffer_scale(g_wl.cursor_surf, sc);
	lx_wl_surface_damage(g_wl.cursor_surf, 0, 0, (int32_t) img->width, (int32_t) img->height);
	lx_wl_void0(g_wl.cursor_surf, 6); /* commit */
	lx_wl_pointer_set_cursor(g_wl.pointer, serial, g_wl.cursor_surf,
	                         (int32_t) img->hotspot_x / sc,
	                         (int32_t) img->hotspot_y / sc);
	g_lx.wl_display_flush(g_wl.dpy);
}

static void
lx_wl_flush_wheel (void)
{
	if (!g_wl.wheel_pending)
		return;
	egfx_host_t *h = g_wl.focus_host;
	double dx = g_wl.wheel_dx;
	double dy = g_wl.wheel_dy;
	bool precise = (g_wl.wheel_axis_source == 1u || g_wl.wheel_axis_source == 2u)
		&& !g_wl.wheel_has_v120_x && !g_wl.wheel_has_v120_y;
	g_wl.wheel_pending = false;
	g_wl.wheel_has_v120_x = false;
	g_wl.wheel_has_v120_y = false;
	g_wl.wheel_axis_source = 0u;
	g_wl.wheel_dx = 0.0;
	g_wl.wheel_dy = 0.0;
	if (!h || !h->surf || (dx == 0.0 && dy == 0.0)
	    || h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
		return;
	egfx_input_event_t ev;
	memset(&ev, 0, sizeof ev);
	ev.type = EGFX_EV_WHEEL;
	ev.code = precise ? 1u : 0u;
	ev.x = g_wl.last_sx + h->wl_sub_ox;
	ev.y = g_wl.last_sy + h->wl_sub_oy;
	ev.dx = dx;
	ev.dy = dy;
	ev.modifiers = lx_wl_current_mods();
	egfx_surface_push_event(h->surf, &ev);
}

static void
lx_wl_ptr_enter (void *data, struct wl_proxy *ptr, uint32_t serial,
                 struct wl_proxy *surface, int32_t sx, int32_t sy)
{
	(void) data; (void) ptr;
	egfx_host_t *h = lx_wl_find_host_by_surf(surface);
	g_wl.focus_host = h;
	g_wl.enter_serial = serial;
	g_wl.wheel_pending = false;
	g_wl.wheel_has_v120_x = false;
	g_wl.wheel_has_v120_y = false;
	g_wl.wheel_dx = 0.0;
	g_wl.wheel_dy = 0.0;
	if (!h || !h->surf)
		return;
	double lx = (double) sx / 256.0;
	double ly = (double) sy / 256.0;
	g_wl.last_sx = lx;
	g_wl.last_sy = ly;
	lx_wl_apply_cursor(h, serial);
	if (h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
		return;
	egfx_input_event_t ev;
	memset(&ev, 0, sizeof ev);
	ev.type = EGFX_EV_POINTER_MOVE;
	ev.x = lx + h->wl_sub_ox;
	ev.y = ly + h->wl_sub_oy;
	ev.modifiers = lx_wl_current_mods();
	egfx_mutex_lock(&h->surf->mu);
	ev.dx = ev.x - h->surf->mouse_x;
	ev.dy = ev.y - h->surf->mouse_y;
	h->surf->mouse_x = ev.x;
	h->surf->mouse_y = ev.y;
	egfx_mutex_unlock(&h->surf->mu);
	egfx_surface_push_event(h->surf, &ev);
}

static void
lx_wl_ptr_leave (void *data, struct wl_proxy *ptr, uint32_t serial,
                 struct wl_proxy *surface)
{
	(void) data; (void) ptr; (void) serial;
	lx_wl_flush_wheel();
	g_wl.pressed_button = 0u;
	egfx_host_t *h = g_wl.focus_host;
	if (h && (!surface || h->wl_surf == surface)) {
		if (h->surf) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->mouse_down = false;
			egfx_mutex_unlock(&h->surf->mu);
			if (h->last_pointer_mode != EGFX_POINTER_PASS_THROUGH) {
				egfx_input_event_t lev;
				memset(&lev, 0, sizeof lev);
				lev.type = EGFX_EV_POINTER_LEAVE;
				lev.x = g_wl.last_sx + h->wl_sub_ox;
				lev.y = g_wl.last_sy + h->wl_sub_oy;
				lev.modifiers = lx_wl_current_mods();
				egfx_surface_push_event(h->surf, &lev);
			}
		}
		g_wl.focus_host = NULL;
	}
}

static void
lx_wl_ptr_motion (void *data, struct wl_proxy *ptr, uint32_t time,
                  int32_t sx, int32_t sy)
{
	(void) data; (void) ptr; (void) time;
	egfx_host_t *h = g_wl.focus_host;
	if (!h || !h->surf)
		return;
	double lx = (double) sx / 256.0;
	double ly = (double) sy / 256.0;
	g_wl.last_sx = lx;
	g_wl.last_sy = ly;
	if (h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
		return;
	egfx_input_event_t ev;
	memset(&ev, 0, sizeof ev);
	ev.type = EGFX_EV_POINTER_MOVE;
	ev.code = g_wl.pressed_button;
	ev.x = lx + h->wl_sub_ox;
	ev.y = ly + h->wl_sub_oy;
	ev.modifiers = lx_wl_current_mods();
	egfx_mutex_lock(&h->surf->mu);
	ev.dx = ev.x - h->surf->mouse_x;
	ev.dy = ev.y - h->surf->mouse_y;
	h->surf->mouse_x = ev.x;
	h->surf->mouse_y = ev.y;
	egfx_mutex_unlock(&h->surf->mu);
	egfx_surface_push_event(h->surf, &ev);
}

static void
lx_wl_ptr_button (void *data, struct wl_proxy *ptr, uint32_t serial,
                  uint32_t time, uint32_t button, uint32_t state)
{
	(void) data; (void) ptr; (void) serial;
	egfx_host_t *h = g_wl.focus_host;
	if (!h || !h->surf
	    || (h->last_pointer_mode != EGFX_POINTER_CAPTURE
	        && h->last_pointer_mode != EGFX_POINTER_LOCK))
		return;
	uint32_t b = 0;
	if (button == 0x110u)      b = 1u; /* BTN_LEFT */
	else if (button == 0x112u) b = 2u; /* BTN_MIDDLE */
	else if (button == 0x111u) b = 3u; /* BTN_RIGHT */
	else return;

	egfx_input_event_t ev;
	memset(&ev, 0, sizeof ev);
	ev.type = (state == 1u) ? EGFX_EV_POINTER_DOWN : EGFX_EV_POINTER_UP;
	ev.code = b;
	ev.x = g_wl.last_sx + h->wl_sub_ox;
	ev.y = g_wl.last_sy + h->wl_sub_oy;
	ev.modifiers = lx_wl_current_mods();
	if (state == 1u) {
		g_wl.pressed_button = b;
		if (g_wl.last_click_btn == b
		    && (time - g_wl.last_click_time) <= 400u
		    && fabs(ev.x - g_wl.last_click_x) <= 6.0
		    && fabs(ev.y - g_wl.last_click_y) <= 6.0)
			g_wl.click_streak++;
		else
			g_wl.click_streak = 1u;
		g_wl.last_click_btn = b;
		g_wl.last_click_time = time;
		g_wl.last_click_x = ev.x;
		g_wl.last_click_y = ev.y;
		ev.clicks = g_wl.click_streak;
		egfx_gamepad_mark_focused(h->surf);
	} else {
		ev.clicks = (g_wl.last_click_btn == b && g_wl.click_streak > 0u)
			? g_wl.click_streak : 1u;
		if (g_wl.pressed_button == b)
			g_wl.pressed_button = 0u;
	}
	egfx_mutex_lock(&h->surf->mu);
	h->surf->mouse_x = ev.x;
	h->surf->mouse_y = ev.y;
	h->surf->mouse_down = (state == 1u);
	egfx_mutex_unlock(&h->surf->mu);
	egfx_surface_push_event(h->surf, &ev);
}

static void
lx_wl_ptr_axis (void *data, struct wl_proxy *ptr, uint32_t time,
                uint32_t axis, int32_t value)
{
	(void) data; (void) ptr; (void) time;
	if (!g_wl.focus_host)
		return;
	double v = (double) value / 256.0;
	bool precise = (g_wl.wheel_axis_source == 1u || g_wl.wheel_axis_source == 2u);
	double step = precise ? v : (v / 15.0);
	/* Match EGFX/macOS sign convention: +dy = scroll up, -dx = scroll right. */
	if (axis == 0u) {
		if (!g_wl.wheel_has_v120_y)
			g_wl.wheel_dy -= step;
	} else if (axis == 1u) {
		if (!g_wl.wheel_has_v120_x)
			g_wl.wheel_dx -= step;
	}
	g_wl.wheel_pending = true;
	if (g_wl.seat_ver < 5u)
		lx_wl_flush_wheel();
}

static void
lx_wl_ptr_frame (void *data, struct wl_proxy *ptr)
{
	(void) data; (void) ptr;
	lx_wl_flush_wheel();
}

static void
lx_wl_ptr_axis_source (void *data, struct wl_proxy *ptr, uint32_t source)
{
	(void) data; (void) ptr;
	g_wl.wheel_axis_source = source;
}

static void
lx_wl_ptr_axis_stop (void *data, struct wl_proxy *ptr, uint32_t time, uint32_t axis)
{ (void) data; (void) ptr; (void) time; (void) axis; }

static void
lx_wl_ptr_axis_discrete (void *data, struct wl_proxy *ptr, uint32_t axis, int32_t discrete)
{
	(void) data; (void) ptr;
	if (!g_wl.focus_host || discrete == 0)
		return;
	if (axis == 0u && !g_wl.wheel_has_v120_y) {
		g_wl.wheel_dy = -(double) discrete;
		g_wl.wheel_has_v120_y = true;
		g_wl.wheel_pending = true;
	} else if (axis == 1u && !g_wl.wheel_has_v120_x) {
		g_wl.wheel_dx = -(double) discrete;
		g_wl.wheel_has_v120_x = true;
		g_wl.wheel_pending = true;
	}
}

static void
lx_wl_ptr_axis_value120 (void *data, struct wl_proxy *ptr, uint32_t axis, int32_t value120)
{
	(void) data; (void) ptr;
	if (!g_wl.focus_host || value120 == 0)
		return;
	if (axis == 0u) {
		if (!g_wl.wheel_has_v120_y) {
			g_wl.wheel_dy = 0.0;
			g_wl.wheel_has_v120_y = true;
		}
		g_wl.wheel_dy -= (double) value120 / 120.0;
		g_wl.wheel_pending = true;
	} else if (axis == 1u) {
		if (!g_wl.wheel_has_v120_x) {
			g_wl.wheel_dx = 0.0;
			g_wl.wheel_has_v120_x = true;
		}
		g_wl.wheel_dx -= (double) value120 / 120.0;
		g_wl.wheel_pending = true;
	}
}

static const struct wl_pointer_listener lx_wl_ptr_lst = {
	lx_wl_ptr_enter,
	lx_wl_ptr_leave,
	lx_wl_ptr_motion,
	lx_wl_ptr_button,
	lx_wl_ptr_axis,
	lx_wl_ptr_frame,
	lx_wl_ptr_axis_source,
	lx_wl_ptr_axis_stop,
	lx_wl_ptr_axis_discrete,
	lx_wl_ptr_axis_value120,
};

static void
lx_wl_seat_caps (void *data, struct wl_proxy *seat, uint32_t caps)
{
	(void) data;
	bool has_ptr = (caps & 1u) != 0u; /* WL_SEAT_CAPABILITY_POINTER */
	if (has_ptr && !g_wl.pointer && g_lx.wl_pointer_iface) {
		g_wl.pointer = lx_wl_new_proxy0(seat, 0, g_lx.wl_pointer_iface);
		if (g_wl.pointer) {
			if (g_wl.ready && g_lx.wl_proxy_set_queue)
				g_lx.wl_proxy_set_queue(g_wl.pointer, NULL);
			g_lx.wl_proxy_add_listener(
				g_wl.pointer, (void (**)(void)) &lx_wl_ptr_lst, NULL);
			if (g_wl.cursor_mgr && !g_wl.cursor_dev) {
				g_wl.cursor_dev = lx_wl_cursor_shape_get_pointer(
					g_wl.cursor_mgr, g_wl.pointer);
				if (g_wl.cursor_dev && g_wl.ready && g_lx.wl_proxy_set_queue)
					g_lx.wl_proxy_set_queue(g_wl.cursor_dev, NULL);
			}
			if (g_wl.ready && g_wl.dpy)
				g_lx.wl_display_flush(g_wl.dpy);
		}
	} else if (!has_ptr && g_wl.pointer) {
		if (g_wl.cursor_dev) {
			lx_wl_destroy_req(g_wl.cursor_dev, 0);
			g_wl.cursor_dev = NULL;
		}
		if (g_wl.seat_ver >= 3u)
			lx_wl_destroy_req(g_wl.pointer, 1); /* wl_pointer.release */
		else
			g_lx.wl_proxy_destroy(g_wl.pointer);
		g_wl.pointer = NULL;
		g_wl.focus_host = NULL;
		if (g_wl.ready && g_wl.dpy)
			g_lx.wl_display_flush(g_wl.dpy);
	}
}

static void
lx_wl_seat_name (void *data, struct wl_proxy *seat, const char *name)
{ (void) data; (void) seat; (void) name; }

static const struct wl_seat_listener lx_wl_seat_lst = {
	lx_wl_seat_caps,
	lx_wl_seat_name,
};

static void
lx_wl_shared_reg_global (void *data, struct wl_proxy *reg, uint32_t name,
                         const char *iface, uint32_t ver)
{
	(void) data;
	if (strcmp(iface, "wl_compositor") == 0 && !g_wl.comp && g_lx.wl_compositor_iface) {
		uint32_t v = ver >= 4u ? 4u : ver;
		g_wl.comp_ver = v;
		g_wl.comp = lx_wl_bind(reg, g_lx.wl_compositor_iface, v, name, iface);
	} else if (strcmp(iface, "wl_seat") == 0 && !g_wl.seat && g_lx.wl_seat_iface) {
		uint32_t v = ver >= 8u ? 8u : ver;
		g_wl.seat_ver = v;
		g_wl.seat = lx_wl_bind(reg, g_lx.wl_seat_iface, v, name, iface);
		if (g_wl.seat)
			g_lx.wl_proxy_add_listener(
				g_wl.seat, (void (**)(void)) &lx_wl_seat_lst, NULL);
	} else if (strcmp(iface, "wl_shm") == 0 && !g_wl.shm && g_lx.wl_shm_iface) {
		g_wl.shm = lx_wl_bind(reg, g_lx.wl_shm_iface, 1u, name, iface);
	} else if (strcmp(iface, "wp_cursor_shape_manager_v1") == 0 && !g_wl.cursor_mgr) {
		g_wl.cursor_mgr = lx_wl_bind(
			reg, &lx_wp_cursor_shape_manager_v1_iface, 1u, name, iface);
	}
}

static void
lx_wl_input_init (struct wl_display *dpy)
{
	if (!dpy || g_wl.initialized || !g_lx.wl_registry_iface || !g_lx.wl_proxy_add_listener)
		return;
	g_wl.initialized = true;
	g_wl.dpy = dpy;

	struct wl_event_queue *q = NULL;
	struct wl_proxy *dpy_proxy = (struct wl_proxy *) dpy;
	void *dpy_wrap = NULL;
	if (g_lx.wl_display_create_queue && g_lx.wl_proxy_set_queue
	    && g_lx.wl_display_roundtrip_queue && g_lx.wl_event_queue_destroy) {
		q = g_lx.wl_display_create_queue(dpy);
		if (q && g_lx.wl_proxy_create_wrapper && g_lx.wl_proxy_wrapper_destroy) {
			dpy_wrap = g_lx.wl_proxy_create_wrapper(dpy);
			if (dpy_wrap) {
				g_lx.wl_proxy_set_queue((struct wl_proxy *) dpy_wrap, q);
				dpy_proxy = (struct wl_proxy *) dpy_wrap;
			}
		}
	}
	struct wl_proxy *reg = lx_wl_new_proxy0(dpy_proxy, 1, g_lx.wl_registry_iface);
	if (dpy_wrap)
		g_lx.wl_proxy_wrapper_destroy(dpy_wrap);
	if (!reg) {
		if (q) g_lx.wl_event_queue_destroy(q);
		return;
	}
	if (q && !dpy_wrap)
		g_lx.wl_proxy_set_queue(reg, q);
	static const struct wl_registry_listener lst = { lx_wl_shared_reg_global, lx_wl_reg_remove };
	g_lx.wl_proxy_add_listener(reg, (void (**)(void)) &lst, NULL);
	if (q)
		g_lx.wl_display_roundtrip_queue(dpy, q);
	else
		g_lx.wl_display_roundtrip(dpy);

	if (g_wl.seat && !g_wl.pointer) {
		if (q)
			g_lx.wl_display_roundtrip_queue(dpy, q);
		else
			g_lx.wl_display_roundtrip(dpy);
	}
	if (g_wl.pointer && g_wl.cursor_mgr && !g_wl.cursor_dev) {
		g_wl.cursor_dev = lx_wl_cursor_shape_get_pointer(
			g_wl.cursor_mgr, g_wl.pointer);
	}

	/* Move persistent proxies onto GDK's default event queue so GTK's main loop
	   dispatches all runtime wl_seat / wl_pointer callbacks on the main thread. */
	if (q) {
		if (g_wl.comp)       g_lx.wl_proxy_set_queue(g_wl.comp, NULL);
		if (g_wl.seat)       g_lx.wl_proxy_set_queue(g_wl.seat, NULL);
		if (g_wl.pointer)    g_lx.wl_proxy_set_queue(g_wl.pointer, NULL);
		if (g_wl.shm)        g_lx.wl_proxy_set_queue(g_wl.shm, NULL);
		if (g_wl.cursor_mgr) g_lx.wl_proxy_set_queue(g_wl.cursor_mgr, NULL);
		if (g_wl.cursor_dev) g_lx.wl_proxy_set_queue(g_wl.cursor_dev, NULL);
		g_lx.wl_proxy_destroy(reg);
		g_lx.wl_event_queue_destroy(q);
	} else {
		g_lx.wl_proxy_destroy(reg);
	}
	g_wl.ready = true;
	g_lx.wl_display_flush(dpy);
}

static void
lx_wl_fixed_origin (void *gw, int32_t *ox, int32_t *oy)
{
	*ox = 0;
	*oy = 0;
	if (!gw || g_lx.is_gtk4 || !g_lx.gtk_widget_translate_coordinates)
		return;
	void *fixed = lx_find_gtk_fixed(gw);
	if (!fixed || fixed == gw)
		return;
	int fx = 0, fy = 0;
	if (g_lx.gtk_widget_translate_coordinates(fixed, gw, 0, 0, &fx, &fy)) {
		*ox = (int32_t) fx;
		*oy = (int32_t) fy;
	}
}

static void
lx_wl_apply_input_region (egfx_host_t *h, bool vis, int32_t lw, int32_t lh,
                          egfx_pointer_mode_t pmode, double right_hit_inset,
                          const egfx_rect_t *holes, int nholes)
{
	if (!h || !h->wl_comp || !h->wl_surf || !g_lx.wl_region_iface)
		return;
	struct wl_proxy *rgn = lx_wl_new_proxy0(h->wl_comp, 1, g_lx.wl_region_iface);
	if (!rgn)
		return;
	if (vis && lw > 0 && lh > 0
	    && (pmode == EGFX_POINTER_CAPTURE || pmode == EGFX_POINTER_LOCK)) {
		int32_t inset = (right_hit_inset > 0.0) ? (int32_t) ceil(right_hit_inset) : 0;
		int32_t hit_w = lw - inset;
		if (hit_w > 0)
			lx_wl_region_add(rgn, 0, 0, hit_w, lh);
		for (int i = 0; i < nholes && holes; i++) {
			int32_t hx = (int32_t) floor(holes[i].x);
			int32_t hy = (int32_t) floor(holes[i].y);
			int32_t hw = (int32_t) ceil(holes[i].x + holes[i].w) - hx;
			int32_t hh = (int32_t) ceil(holes[i].y + holes[i].h) - hy;
			if (hw > 0 && hh > 0)
				lx_wl_region_subtract(rgn, hx, hy, hw, hh);
		}
	}
	lx_wl_set_input_region(h->wl_surf, rgn);
	lx_wl_destroy_req(rgn, 0);
	lx_wl_void0(h->wl_surf, 6); /* commit double-buffered input region */
}

static int
lx_wl_host_z_cmp (const void *a, const void *b)
{
	const egfx_host_t *ha = *(const egfx_host_t *const *) a;
	const egfx_host_t *hb = *(const egfx_host_t *const *) b;
	if (ha->last_wl_eff_z != hb->last_wl_eff_z)
		return (ha->last_wl_eff_z < hb->last_wl_eff_z) ? -1 : 1;
	if (ha->wl_seq != hb->wl_seq)
		return (ha->wl_seq < hb->wl_seq) ? -1 : 1;
	return 0;
}

static void
lx_wl_restack_parent (struct wl_proxy *wl_parent, struct wl_display *dpy)
{
	if (!wl_parent)
		return;
	egfx_host_t *list[LX_WL_MAX_HOSTS];
	int n = 0;
	for (int i = 0; i < g_wl.host_count; i++) {
		egfx_host_t *h = g_wl.hosts[i];
		if (h && h->wayland && !h->native_container && h->last_vis
		    && h->wl_parent == wl_parent && h->wl_subsurf && h->wl_surf
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
			list[n++] = h;
	}
	if (n <= 0)
		return;
	qsort(list, (size_t) n, sizeof(list[0]), lx_wl_host_z_cmp);
	lx_wl_subsurface_place_above(list[0]->wl_subsurf, wl_parent);
	for (int i = 1; i < n; i++)
		lx_wl_subsurface_place_above(list[i]->wl_subsurf, list[i - 1]->wl_surf);
	lx_wl_void0(wl_parent, 6); /* commit parent to latch stacking order */
	if (dpy)
		g_lx.wl_display_flush(dpy);
}

static int
lx_wl_gtk_hover_cb (void *widget, void *ev_ptr, void *data)
{
	(void) data;
	if (!widget || !ev_ptr || g_lx.is_gtk4 || g_wl.host_count <= 0)
		return 0;
	void *top_gwin = g_lx.gtk_widget_get_window ? g_lx.gtk_widget_get_window(widget) : NULL;
	if (!top_gwin)
		return 0;
	struct wl_proxy *wl_parent = lx_gtk_surface_get_wl_surface(top_gwin);
	if (!wl_parent)
		return 0;
	lx_gdk_event_motion_t *mev = (lx_gdk_event_motion_t *) ev_ptr;
	double wx = mev->x, wy = mev->y;
	void *cur = mev->window;
	int depth = 0;
	while (cur && cur != top_gwin && depth++ < 16
	       && g_lx.gdk_window_coords_to_parent && g_lx.gdk_window_get_parent) {
		double px = wx, py = wy;
		g_lx.gdk_window_coords_to_parent(cur, wx, wy, &px, &py);
		wx = px;
		wy = py;
		cur = g_lx.gdk_window_get_parent(cur);
	}
	uint32_t mods = 0;
	if (mev->state & (1u << 0)) mods |= EGFX_MOD_SHIFT;
	if (mev->state & (1u << 2)) mods |= EGFX_MOD_CTRL;
	if (mev->state & (1u << 3)) mods |= EGFX_MOD_ALT;
	if (mev->state & ((1u << 6) | (1u << 26))) mods |= EGFX_MOD_SUPER;

	for (int i = 0; i < g_wl.host_count; i++) {
		egfx_host_t *h = g_wl.hosts[i];
		if (!h || !h->surf || !h->last_vis
		    || h->wl_parent != wl_parent
		    || h->last_pointer_mode != EGFX_POINTER_HOVER
		    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
			continue;
		double rx = wx - (double) h->last_wl_x;
		double ry = wy - (double) h->last_wl_y;
		if (rx >= 0.0 && ry >= 0.0
		    && rx < (double) h->last_wl_lw && ry < (double) h->last_wl_lh) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			ev.type = EGFX_EV_POINTER_MOVE;
			ev.x = rx + h->wl_sub_ox;
			ev.y = ry + h->wl_sub_oy;
			ev.modifiers = mods;
			egfx_mutex_lock(&h->surf->mu);
			ev.dx = ev.x - h->surf->mouse_x;
			ev.dy = ev.y - h->surf->mouse_y;
			h->surf->mouse_x = ev.x;
			h->surf->mouse_y = ev.y;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_surface_push_event(h->surf, &ev);
		}
	}
	return 0; /* passive observer: never intercept Emacs events */
}

static void
lx_wl_ensure_hover_observer (void *gw)
{
	if (!gw || g_lx.is_gtk4 || !g_lx.g_object_get_data || !g_lx.g_object_set_data
	    || !g_lx.g_signal_connect_data)
		return;
	if (g_lx.g_object_get_data(gw, "egfx-wl-hover-obs"))
		return;
	g_lx.g_signal_connect_data(
		gw, "motion-notify-event", (void *) lx_wl_gtk_hover_cb,
		NULL, NULL, 0);
	g_lx.g_object_set_data(gw, "egfx-wl-hover-obs", (void *) (uintptr_t) 1);
}

static uint32_t
lx_x11_mods (unsigned int st)
{
	uint32_t m = 0;
	if (st & (1u << 0)) m |= EGFX_MOD_SHIFT;
	if (st & (1u << 2)) m |= EGFX_MOD_CTRL;
	if (st & (1u << 3)) m |= EGFX_MOD_ALT;
	if (st & (1u << 6)) m |= EGFX_MOD_SUPER;
	return m;
}

static void
lx_drain_x11_events (egfx_host_t *h, egfx_pointer_mode_t pmode,
                     egfx_keyboard_mode_t kmode, int scale)
{
	if (!h || h->wayland || !h->xdpy || !g_lx.XPending || !g_lx.XNextEvent)
		return;
	double sc = scale > 0 ? (double) scale : 1.0;
	while (g_lx.XPending(h->xdpy) > 0) {
		lx_xevent_t xev;
		memset(&xev, 0, sizeof xev);
		g_lx.XNextEvent(h->xdpy, &xev);
		if (pmode == EGFX_POINTER_PASS_THROUGH || !h->surf)
			continue;
		egfx_input_event_t ev;
		memset(&ev, 0, sizeof ev);
		ev.x = (double) xev.in.x / sc;
		ev.y = (double) xev.in.y / sc;
		ev.modifiers = lx_x11_mods(xev.in.state);
		if (xev.type == LX_LEAVE_NOTIFY) {
			if ((xev.in.state & ((1u << 8) | (1u << 9) | (1u << 10))) == 0) {
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				ev.type = EGFX_EV_POINTER_LEAVE;
				egfx_surface_push_event(h->surf, &ev);
			}
			continue;
		}
		if (xev.type == LX_MOTION_NOTIFY) {
			ev.type = EGFX_EV_POINTER_MOVE;
			if (xev.in.state & (1u << 8))      ev.code = 1u;
			else if (xev.in.state & (1u << 9)) ev.code = 2u;
			else if (xev.in.state & (1u << 10)) ev.code = 3u;
			egfx_mutex_lock(&h->surf->mu);
			ev.dx = ev.x - h->surf->mouse_x;
			ev.dy = ev.y - h->surf->mouse_y;
			h->surf->mouse_x = ev.x;
			h->surf->mouse_y = ev.y;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_surface_push_event(h->surf, &ev);
		} else if (xev.type == LX_BUTTON_PRESS || xev.type == LX_BUTTON_RELEASE) {
			unsigned int b = xev.in.detail;
			if (xev.type == LX_BUTTON_PRESS && b >= 4 && b <= 7) {
				ev.type = EGFX_EV_WHEEL;
				if (b == 4) ev.dy = 1.0;
				else if (b == 5) ev.dy = -1.0;
				else if (b == 6) ev.dx = 1.0;
				else if (b == 7) ev.dx = -1.0;
				egfx_surface_push_event(h->surf, &ev);
			} else if (b >= 1 && b <= 3) {
				bool is_press = (xev.type == LX_BUTTON_PRESS);
				ev.type = is_press ? EGFX_EV_POINTER_DOWN : EGFX_EV_POINTER_UP;
				ev.code = b;
				ev.clicks = egfx_click_tracker_feed(
					&h->x11_click_tracker, b, is_press, ev.x, ev.y,
					(uint64_t) xev.in.time, 400ULL, 6.0);
				if (xev.type == LX_BUTTON_PRESS)
					egfx_gamepad_mark_focused(h->surf);
				if (xev.type == LX_BUTTON_PRESS
				    && (kmode == EGFX_KEYBOARD_RAW || kmode == EGFX_KEYBOARD_IME || pmode == EGFX_POINTER_LOCK)
				    && g_lx.XSetInputFocus) {
					g_lx.XSetInputFocus(h->xdpy, h->x_win, LX_REVERT_PARENT, 0UL);
				}
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_x = ev.x;
				h->surf->mouse_y = ev.y;
				if (xev.type == LX_BUTTON_PRESS) h->surf->mouse_down = true;
				if (xev.type == LX_BUTTON_RELEASE) h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				egfx_surface_push_event(h->surf, &ev);
			}
		} else if ((xev.type == LX_KEY_PRESS || xev.type == LX_KEY_RELEASE)
		           && (kmode == EGFX_KEYBOARD_RAW || kmode == EGFX_KEYBOARD_IME)) {
			ev.type = (xev.type == LX_KEY_PRESS) ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
			ev.code = egfx_key_from_x11(xev.in.detail);
			bool lx_escape = (xev.type == LX_KEY_PRESS && kmode == EGFX_KEYBOARD_RAW) && (
				(ev.code == EGFX_KEY_ESCAPE && ev.modifiers == 0)
				|| (ev.modifiers == EGFX_MOD_CTRL
				    && (ev.code == EGFX_KEY_G || ev.code == EGFX_KEY_X || ev.code == EGFX_KEY_H))
				|| (ev.modifiers == EGFX_MOD_ALT && ev.code == EGFX_KEY_X));
			if (!(lx_escape && ev.code != EGFX_KEY_ESCAPE))
				egfx_surface_push_event(h->surf, &ev);
			if (lx_escape && h->x_parent && g_lx.XSetInputFocus)
				g_lx.XSetInputFocus(h->xdpy, h->x_parent, LX_REVERT_PARENT, 0UL);
		} else if ((xev.type == LX_FOCUS_IN || xev.type == LX_FOCUS_OUT)
		           && (kmode == EGFX_KEYBOARD_RAW || kmode == EGFX_KEYBOARD_IME)) {
			egfx_input_event_t fev;
			memset(&fev, 0, sizeof fev);
			fev.type = (xev.type == LX_FOCUS_IN) ? EGFX_EV_FOCUS_IN : EGFX_EV_FOCUS_OUT;
			egfx_surface_push_event(h->surf, &fev);
		}
	}
}

static void
lx_apply_x11_shapes (egfx_host_t *h, int cw, int ch, int sc,
                     double corner_r, double right_hit_inset,
                     egfx_pointer_mode_t pmode,
                     const egfx_rect_t *holes, int nholes)
{
	if (!g_lx.XShapeCombineRectangles || cw <= 0 || ch <= 0)
		return;
	XRectangle full = { 0, 0, (unsigned short) cw, (unsigned short) ch };
	int rad = (int) llround(corner_r * sc);
	if (rad > cw / 2) rad = cw / 2;
	if (rad > ch / 2) rad = ch / 2;
	if (rad > 1) {
		int max_rects = rad * 2 + 1;
		XRectangle *rects = malloc((size_t) max_rects * sizeof(XRectangle));
		if (rects) {
			int nr = 0;
			for (int y = 0; y < rad; y++) {
				double dy = (double) (rad - y) - 0.5;
				int inset = rad - (int) floor(sqrt(fmax(0.0, (double) rad * rad - dy * dy)));
				if (inset < 0) inset = 0;
				int rw = cw - inset * 2;
				if (rw > 0) {
					rects[nr++] = (XRectangle) { (short) inset, (short) y, (unsigned short) rw, 1 };
					rects[nr++] = (XRectangle) { (short) inset, (short) (ch - 1 - y), (unsigned short) rw, 1 };
				}
			}
			if (ch > rad * 2)
				rects[nr++] = (XRectangle) { 0, (short) rad, (unsigned short) cw, (unsigned short) (ch - rad * 2) };
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
			                             0, 0, rects, nr, LX_SHAPE_SET, 0);
			free(rects);
		}
	} else {
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
		                             0, 0, &full, 1, LX_SHAPE_SET, 0);
	}
	for (int i = 0; i < nholes; i++) {
		XRectangle hr = {
			(short) llround(holes[i].x * sc),
			(short) llround(holes[i].y * sc),
			(unsigned short) llround(holes[i].w * sc),
			(unsigned short) llround(holes[i].h * sc)
		};
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
		                             0, 0, &hr, 1, LX_SHAPE_SUBTRACT, 0);
	}
	if (pmode == EGFX_POINTER_PASS_THROUGH) {
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_win,  LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
	} else {
		int inset_px = right_hit_inset > 0.0 ? (int) llround(right_hit_inset * sc) : 0;
		int in_w = (inset_px > 0 && cw > inset_px) ? (cw - inset_px) : cw;
		XRectangle in_rect = { 0, 0, (unsigned short) in_w, (unsigned short) ch };
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, &in_rect, 1, LX_SHAPE_SET, 0);
		for (int i = 0; i < nholes; i++) {
			XRectangle hr = {
				(short) llround(holes[i].x * sc),
				(short) llround(holes[i].y * sc),
				(unsigned short) llround(holes[i].w * sc),
				(unsigned short) llround(holes[i].h * sc)
			};
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT,
			                             0, 0, &hr, 1, LX_SHAPE_SUBTRACT, 0);
		}
		XRectangle full_w = { 0, 0, 32767, 32767 };
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_win, LX_SHAPE_INPUT, 0, 0, &full_w, 1, LX_SHAPE_SET, 0);
	}
}

static void *
lx_render_thread (void *arg)
{
	egfx_host_t *h = (egfx_host_t *) arg;
	bool ok = false;

	if (!lx_ensure_vulkan())
		goto init_fail;

	if (!h->wayland) {
		h->xdpy = g_lx.XOpenDisplay(NULL);
		if (!h->xdpy || !g_vk.vkCreateXlibSurfaceKHR)
			goto init_fail;
		lx_register_dpy(h->xdpy);
		int scr = g_lx.XDefaultScreen(h->xdpy);
		Window root = g_lx.XRootWindow(h->xdpy, scr);

		int depth = 0;
		XVisual *vis = NULL;
		XVisualInfo vi;
		memset(&vi, 0, sizeof vi);
		if (g_lx.XMatchVisualInfo
		    && g_lx.XMatchVisualInfo(h->xdpy, scr, 32, LX_TRUE_COLOR, &vi)) {
			depth = vi.depth;
			vis = vi.visual;
		} else if (g_lx.XDefaultDepth && g_lx.XDefaultVisual) {
			depth = g_lx.XDefaultDepth(h->xdpy, scr);
			vis = g_lx.XDefaultVisual(h->xdpy, scr);
		}
		if (!vis || depth <= 0)
			goto init_fail;

		h->x_cmap = g_lx.XCreateColormap(h->xdpy, root, vis, LX_ALLOC_NONE);
		XSetWindowAttributes swa;
		memset(&swa, 0, sizeof swa);
		swa.background_pixmap = LX_NONE;
		swa.border_pixel = 0;
		swa.colormap = h->x_cmap;
		unsigned long mask = LX_CW_BACK_PIXMAP | LX_CW_BORDER_PIX | LX_CW_COLORMAP;

		/* Outer clipping container + inner full-size Vulkan child window. */
		h->x_clip = g_lx.XCreateWindow(h->xdpy, root, 0, 0, 2, 2, 0,
		                               depth, LX_INPUT_OUTPUT, vis, mask, &swa);
		h->x_win = g_lx.XCreateWindow(h->xdpy, h->x_clip, 0, 0, 2, 2, 0,
		                              depth, LX_INPUT_OUTPUT, vis, mask, &swa);
		if (!h->x_clip || !h->x_win)
			goto init_fail;
		if (g_lx.XShapeCombineRectangles) {
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_win,  LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
		}
		g_lx.XMapWindow(h->xdpy, h->x_win);
		g_lx.XFlush(h->xdpy);

		VkXlibSurfaceCreateInfoKHR sci;
		memset(&sci, 0, sizeof sci);
		sci.sType = VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR;
		sci.dpy = h->xdpy;
		sci.window = h->x_win;
		if (g_vk.vkCreateXlibSurfaceKHR(g_vk.instance, &sci, NULL, &h->vk_surface) != VK_SUCCESS
		    || h->vk_surface == VK_NULL_HANDLE)
			goto init_fail;
	} else {
		if (!g_vk.vkCreateWaylandSurfaceKHR)
			goto init_fail;
		VkWaylandSurfaceCreateInfoKHR sci;
		memset(&sci, 0, sizeof sci);
		sci.sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR;
		sci.display = h->wl_dpy;
		sci.surface = h->wl_surf;
		if (g_vk.vkCreateWaylandSurfaceKHR(g_vk.instance, &sci, NULL, &h->vk_surface) != VK_SUCCESS
		    || h->vk_surface == VK_NULL_HANDLE)
			goto init_fail;
	}

	if (g_vk.vkGetPhysicalDeviceSurfaceSupportKHR) {
		VkBool32 sup = VK_FALSE;
		if (g_vk.vkGetPhysicalDeviceSurfaceSupportKHR(
			    g_vk.phys_dev, g_vk.qfam, h->vk_surface, &sup) != VK_SUCCESS || !sup)
			goto init_fail;
	}

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_VULKAN;
	desc.vk_instance = g_vk.instance;
	desc.vk_physical_device = g_vk.phys_dev;
	desc.vk_device = g_vk.device;
	desc.vk_queue = g_vk.queue;
	desc.vk_queue_family = g_vk.qfam;
	desc.vk_surface = h->vk_surface;
	desc.vk_get_instance_proc_addr = (void *) g_vk.vkGetInstanceProcAddr;
	desc.vk_get_device_proc_addr = (void *) g_vk.vkGetDeviceProcAddr;
	h->surf->gpu_desc = desc;

	if (h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	h->surf->gpu_ready = (!h->surf->vtable || !h->surf->vtable->create
	                      || h->surf->provider_user != NULL);
	ok = h->surf->gpu_ready;

init_fail:
	pthread_mutex_lock(&h->mu);
	h->init_ok = ok;
	h->init_done = true;
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (!ok) goto cleanup;

	int cur_w = 2, cur_h = 2, cur_scale = 1;
	bool wl_mapped = false;
	uint64_t last_frame_ns = 0;
	bool last_render_failed = false;
	for (;;) {
		pthread_mutex_lock(&h->mu);
		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && h->want_pacing == EGFX_PACING_VSYNC;
		double wfps = h->want_fps;
		bool has_x_events = (!h->wayland && h->xdpy && g_lx.XPending
		                     && g_lx.XPending(h->xdpy) > 0);
		bool has_work = atomic_load_explicit(&h->destroyed, memory_order_acquire) != 0
			|| h->geom_dirty || h->pending_grab_op != NULL
			|| h->pending_gpu_op != NULL
			|| h->want_cursor_kind != h->cur_cursor_kind
			|| atomic_load_explicit(&h->dirty, memory_order_acquire) != 0
			|| has_x_events;
		pthread_mutex_unlock(&h->mu);

		if (!has_work) {
			int timeout_ms = -1;
			if (vsync && cur_w > 0 && cur_h > 0 && egfx_core_needs_redraw(h->surf)) {
				if (last_render_failed) {
					timeout_ms = 16;
				} else if (wfps > 0.0) {
					uint64_t period_ns = (uint64_t) llround(1e9 / wfps);
					uint64_t now_ns = lx_mono_ns();
					if (last_frame_ns == 0 || now_ns >= last_frame_ns + period_ns)
						timeout_ms = 0;
					else
						timeout_ms = (int) ((last_frame_ns + period_ns - now_ns + 999999ULL) / 1000000ULL);
				} else {
					/* Native VSYNC: let Vulkan FIFO_KHR pace frames directly. */
					timeout_ms = 0;
				}
			}
			if (timeout_ms != 0) {
				if (h->wake_fd >= 0) {
					struct pollfd pfds[2];
					nfds_t nfds = 1;
					pfds[0].fd = h->wake_fd;
					pfds[0].events = POLLIN;
					pfds[0].revents = 0;
					if (!h->wayland && h->xdpy && g_lx.XConnectionNumber) {
						pfds[1].fd = g_lx.XConnectionNumber(h->xdpy);
						pfds[1].events = POLLIN;
						pfds[1].revents = 0;
						nfds = 2;
					}
					int pr = poll(pfds, nfds, timeout_ms);
					if (pr > 0 && (pfds[0].revents & POLLIN)) {
						uint64_t cnt = 0;
						while (read(h->wake_fd, &cnt, sizeof cnt) > 0) {}
					}
				} else {
					pthread_mutex_lock(&h->mu);
					if (!atomic_load_explicit(&h->destroyed, memory_order_acquire)
					    && !h->geom_dirty && !h->pending_grab_op && !h->pending_gpu_op
					    && h->want_cursor_kind == h->cur_cursor_kind
					    && !atomic_load_explicit(&h->dirty, memory_order_acquire)) {
						if (timeout_ms < 0) {
							pthread_cond_wait(&h->cv, &h->mu);
						} else {
							struct timespec ts;
							clock_gettime(CLOCK_MONOTONIC, &ts);
							ts.tv_sec += timeout_ms / 1000;
							ts.tv_nsec += (long) (timeout_ms % 1000) * 1000000L;
							if (ts.tv_nsec >= 1000000000L) {
								ts.tv_sec++;
								ts.tv_nsec -= 1000000000L;
							}
							pthread_cond_timedwait(&h->cv, &h->mu, &ts);
						}
					}
					pthread_mutex_unlock(&h->mu);
				}
			}
		}

		pthread_mutex_lock(&h->mu);
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			if (h->pending_gpu_op) {
				lx_gpu_op_t *op = h->pending_gpu_op;
				h->pending_gpu_op = NULL;
				op->done = true;
				op->ok = false;
				if (--op->refcount == 0) free(op);
			}
			if (h->pending_grab_op) {
				lx_grab_op_t *gop = h->pending_grab_op;
				h->pending_grab_op = NULL;
				gop->done = true;
				gop->ok = false;
				if (--gop->refcount == 0) { free(gop->buf); free(gop); }
			}
			pthread_cond_broadcast(&h->done_cv);
			pthread_mutex_unlock(&h->mu);
			break;
		}
		vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		vsync = vis && h->want_pacing == EGFX_PACING_VSYNC;
		bool do_geom = h->geom_dirty; h->geom_dirty = false;
		bool wvis = h->want_vis;
		Window wxp = h->want_x_parent;
		int cx = h->want_cx, cy = h->want_cy, cw = h->want_cw, ch = h->want_ch;
		int rx = h->want_rx, ry = h->want_ry, rw = h->want_w, rh = h->want_h;
		int sc = h->want_scale > 0 ? h->want_scale : 1;
		egfx_pointer_mode_t pmode = h->want_pointer_mode;
		egfx_keyboard_mode_t kmode = h->want_keyboard_mode;
		double cradius = h->want_corner_radius;
		double rhit_inset = h->want_right_hit_inset;
		int nholes = h->want_hole_count;
		int wcursor = h->want_cursor_kind;
		egfx_rect_t holes[EGFX_MAX_HOLES];
		if (nholes > 0) memcpy(holes, h->want_holes, (size_t) nholes * sizeof(egfx_rect_t));
		lx_gpu_op_t *gpu_op = h->pending_gpu_op;
		if (gpu_op) {
			h->pending_gpu_op = NULL;
			if (!gpu_op->cancelled)
				gpu_op->started = true;
		}
		lx_grab_op_t *grab_op = h->pending_grab_op;
		if (grab_op)
			h->pending_grab_op = NULL;
		pthread_mutex_unlock(&h->mu);

		if (do_geom) {
			if (h->wayland && !wvis && wl_mapped) {
				lx_wl_attach(h->wl_surf, NULL, 0, 0); /* detach buffer */
				lx_wl_void0(h->wl_surf, 6);           /* commit */
				g_lx.wl_display_flush(h->wl_dpy);
				wl_mapped = false;
			}
			if (!h->wayland) {
				if (!wvis) {
					if (h->x_mapped) {
						g_lx.XUnmapWindow(h->xdpy, h->x_clip);
						g_lx.XFlush(h->xdpy);
						h->x_mapped = false;
					}
				} else {
					bool reparented = false;
					if (wxp && wxp != h->x_parent) {
						g_lx.XReparentWindow(h->xdpy, h->x_clip, wxp, cx, cy);
						h->x_parent = wxp;
						reparented = true;
					}
					g_lx.XMoveResizeWindow(h->xdpy, h->x_clip, cx, cy, (unsigned int) cw, (unsigned int) ch);
					g_lx.XMoveResizeWindow(h->xdpy, h->x_win, rx, ry, (unsigned int) rw, (unsigned int) rh);
					lx_apply_x11_shapes(h, cw, ch, sc, cradius, rhit_inset, pmode, holes, nholes);
					if (g_lx.XSelectInput) {
						long evmask = 0;
						if (pmode == EGFX_POINTER_HOVER)
							evmask |= LX_MASK_MOTION | LX_MASK_LEAVE;
						else if (pmode == EGFX_POINTER_CAPTURE || pmode == EGFX_POINTER_LOCK)
							evmask |= LX_MASK_MOTION | LX_MASK_LEAVE | LX_MASK_BTN_PRESS | LX_MASK_BTN_REL;
						if (kmode == EGFX_KEYBOARD_RAW || kmode == EGFX_KEYBOARD_IME || pmode == EGFX_POINTER_LOCK)
							evmask |= LX_MASK_KEY_PRESS | LX_MASK_KEY_REL | LX_MASK_FOCUS;
						g_lx.XSelectInput(h->xdpy, h->x_win, evmask);
					}
					bool just_mapped = !h->x_mapped;
					if (just_mapped) {
						g_lx.XMapWindow(h->xdpy, h->x_clip);
						h->x_mapped = true;
					}
					if (just_mapped || reparented)
						g_lx.XRaiseWindow(h->xdpy, h->x_clip);
					g_lx.XFlush(h->xdpy);
				}
			}
			if (wvis) {
				bool ext_sc = false;
				if (h->wayland && h->surf) {
					egfx_mutex_lock(&h->surf->mu);
					ext_sc = h->surf->external_swapchain;
					egfx_mutex_unlock(&h->surf->mu);
				}
				int next_w = ext_sc ? cw : rw;
				int next_h = ext_sc ? ch : rh;
				if (h->surf) {
					if (h->wayland && !ext_sc)
						egfx_core_set_surface_subviewport(h->surf, cw, ch, rx, ry);
					else
						egfx_core_set_surface_subviewport(h->surf, 0, 0, 0, 0);
				}
				if ((next_w != cur_w || next_h != cur_h || sc != cur_scale)
				    && h->surf && next_w > 0 && next_h > 0) {
					egfx_mutex_lock(&h->surf->mu);
					h->surf->phys_w = next_w;
					h->surf->phys_h = next_h;
					h->surf->scale = (double) sc;
					egfx_mutex_unlock(&h->surf->mu);
					egfx_core_resize_surface(h->surf, next_w, next_h, (double) sc);
				}
				cur_w = next_w;
				cur_h = next_h;
				cur_scale = sc;
			}
		}

		lx_drain_x11_events(h, pmode, kmode, cur_scale);

		if (!h->wayland && h->xdpy && h->x_win && wcursor != h->cur_cursor_kind) {
			h->cur_cursor_kind = wcursor;
			if (h->x_cursor && g_lx.XFreeCursor) {
				g_lx.XFreeCursor(h->xdpy, h->x_cursor);
				h->x_cursor = 0;
			}
			unsigned int shape = 0;
			switch (wcursor) {
			case 1: shape = 60u;  break; /* XC_hand2 */
			case 2: shape = 152u; break; /* XC_xterm */
			case 3: shape = 108u; break; /* XC_sb_h_double_arrow */
			case 4: shape = 116u; break; /* XC_sb_v_double_arrow */
			case 5: shape = 52u;  break; /* XC_fleur */
			default: shape = 0u;  break;
			}
			if (shape > 0 && g_lx.XCreateFontCursor && g_lx.XDefineCursor) {
				h->x_cursor = g_lx.XCreateFontCursor(h->xdpy, shape);
				if (h->x_cursor)
					g_lx.XDefineCursor(h->xdpy, h->x_win, h->x_cursor);
			} else if (g_lx.XUndefineCursor) {
				g_lx.XUndefineCursor(h->xdpy, h->x_win);
			}
			g_lx.XFlush(h->xdpy);
		}

		if (gpu_op) {
			bool cok = (!gpu_op->cancelled && gpu_op->fn) ? gpu_op->fn(gpu_op->ctx) : false;
			pthread_mutex_lock(&h->mu);
			gpu_op->ok = cok;
			gpu_op->done = true;
			bool should_free = (--gpu_op->refcount == 0);
			pthread_cond_broadcast(&h->done_cv);
			pthread_mutex_unlock(&h->mu);
			if (should_free)
				free(gpu_op);
		}

		if (grab_op) {
			bool gok = (!grab_op->cancelled && grab_op->buf)
				? egfx_core_grab_rgba(h->surf, grab_op->w, grab_op->h, grab_op->buf)
				: false;
			pthread_mutex_lock(&h->mu);
			grab_op->ok = gok;
			grab_op->done = true;
			bool should_free = (--grab_op->refcount == 0);
			pthread_cond_broadcast(&h->done_cv);
			pthread_mutex_unlock(&h->mu);
			if (should_free) {
				free(grab_op->buf);
				free(grab_op);
			}
		}

		bool was_dirty = atomic_exchange_explicit(&h->dirty, 0, memory_order_acq_rel) != 0;
		bool active_vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		if (active_vis && cur_w > 0 && cur_h > 0
		    && (was_dirty || do_geom || (vsync && egfx_core_needs_redraw(h->surf)))) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = cur_w;
			h->surf->phys_h = cur_h;
			h->surf->scale = (double) cur_scale;
			egfx_mutex_unlock(&h->surf->mu);
			if (h->wayland && h->wl_scale != cur_scale) {
				lx_wl_set_buffer_scale(h->wl_surf, cur_scale);
				h->wl_scale = cur_scale;
			}
			egfx_render_status_t st = egfx_core_render_surface(h->surf, cur_w, cur_h);
			if (st == EGFX_RENDER_PRESENTED) {
				wl_mapped = h->wayland;
				last_render_failed = false;
				last_frame_ns = lx_mono_ns();
				atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_release);
				pthread_mutex_lock(&h->mu);
				pthread_cond_broadcast(&h->done_cv);
				pthread_mutex_unlock(&h->mu);
			} else {
				last_render_failed = (st == EGFX_RENDER_BUSY);
			}
		} else if (!active_vis && was_dirty && h->surf) {
			egfx_core_drain_hidden(h->surf);
		}
	}

cleanup:
	/* Vulkan spec: destroy swapchain/provider BEFORE VkSurfaceKHR,
	   and VkSurfaceKHR BEFORE native X11 Window / Wayland surface. */
	if (h->surf) {
		if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		egfx_core_destroy_blitter(h->surf);
	}
	if (h->vk_surface != VK_NULL_HANDLE && g_vk.vkDestroySurfaceKHR) {
		g_vk.vkDestroySurfaceKHR(g_vk.instance, h->vk_surface, NULL);
		h->vk_surface = VK_NULL_HANDLE;
	}
	if (h->xdpy) {
		if (h->x_cursor && g_lx.XFreeCursor) {
			g_lx.XFreeCursor(h->xdpy, h->x_cursor);
			h->x_cursor = 0;
		}
		if (h->x_win)  g_lx.XDestroyWindow(h->xdpy, h->x_win);
		if (h->x_clip) g_lx.XDestroyWindow(h->xdpy, h->x_clip);
		if (h->x_cmap) g_lx.XFreeColormap(h->xdpy, h->x_cmap);
		lx_unregister_dpy(h->xdpy);
		g_lx.XCloseDisplay(h->xdpy);
		h->xdpy = NULL;
	}
	return NULL;
}

static bool
lx_x11_is_composited (void)
{
	if (g_lx.gdk_display_get_default && g_lx.gdk_display_is_composited) {
		void *gd = g_lx.gdk_display_get_default();
		if (gd)
			return g_lx.gdk_display_is_composited(gd) != 0;
	}
	const char *d = getenv("DISPLAY");
	if (!d || !d[0] || !g_lx.XOpenDisplay || !g_lx.XCloseDisplay
	    || !g_lx.XDefaultScreen || !g_lx.XInternAtom || !g_lx.XGetSelectionOwner)
		return false;
	Display *dpy = g_lx.XOpenDisplay(NULL);
	if (!dpy)
		return false;
	int scr = g_lx.XDefaultScreen(dpy);
	char atom_name[32];
	snprintf(atom_name, sizeof atom_name, "_NET_WM_CM_S%d", scr);
	unsigned long cm_atom = g_lx.XInternAtom(dpy, atom_name, 1);
	bool comp = (cm_atom != 0 && g_lx.XGetSelectionOwner(dpy, cm_atom) != 0);
	if (comp && g_lx.XMatchVisualInfo) {
		XVisualInfo vi;
		memset(&vi, 0, sizeof vi);
		if (!g_lx.XMatchVisualInfo(dpy, scr, 32, LX_TRUE_COLOR, &vi))
			comp = false;
	}
	g_lx.XCloseDisplay(dpy);
	return comp;
}

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out) return;
	lx_ensure_libs();
	bool wl = lx_is_wayland();
	out->platform = wl ? EGFX_PLATFORM_WAYLAND : EGFX_PLATFORM_X11;
	out->platform_name = "linux";
	out->display_name = wl ? "wayland" : "x11";
	out->gpu_api_name = "vulkan";
	out->supports_transparent = wl ? true : lx_x11_is_composited();
	out->supports_region_mask = wl ? true : (g_lx.XShapeCombineRectangles != NULL);
	out->supports_gestures = false;
	out->supports_capture_keys = !wl && (g_lx.XSelectInput != NULL);
	out->supports_pointer_lock = !wl && (g_lx.XSelectInput != NULL);
	out->supports_gamepad = egfx_gamepad_os_supported();
	out->supports_subsurface = wl;
}

bool
egfx_host_platform_available (void)
{
	lx_ensure_libs();
	if (!lx_ensure_vulkan())
		return false;
	if (lx_is_wayland())
		return g_vk.has_wayland && g_vk.vkCreateWaylandSurfaceKHR != NULL;
	const char *d = getenv("DISPLAY");
	if (d && d[0] && lx_has_x11_vk()) {
		Display *t = g_lx.XOpenDisplay(NULL);
		if (t) { g_lx.XCloseDisplay(t); return true; }
	}
	return false;
}

bool
egfx_host_native_container_available (void)
{
	lx_ensure_libs();
	if (g_lx.is_gtk4)
		return false;
	if (!g_lx.gtk_window_list_toplevels || !g_lx.gtk_box_new
	    || !g_lx.gtk_fixed_put || !g_lx.gtk_fixed_move
	    || !g_lx.gtk_widget_set_size_request || !g_lx.gtk_widget_show
	    || !g_lx.gtk_widget_hide || !g_lx.gtk_widget_destroy
	    || !g_lx.g_object_ref_sink
	    || !g_lx.g_signal_connect_data || !g_lx.g_signal_handler_disconnect)
		return false;
	void *gw = lx_find_gtk_win(NULL, 0, 0);
	return gw != NULL && lx_find_gtk_fixed(gw) != NULL;
}

static void
lx_gtk_win_destroyed_cb (void *widget, void *data)
{
	egfx_host_t *h = (egfx_host_t *) data;
	if (!h || h->gtk_win != widget)
		return;
	h->gtk_win = NULL;
	h->gtk_parent_fixed = NULL;
	h->gtk_win_destroy_id = 0;
	egfx_host_fsm_invalidate_parent(&h->fsm);
}

static void
lx_gtk_set_win (egfx_host_t *h, void *gw)
{
	if (!h || h->gtk_win == gw)
		return;
	if (h->gtk_win && h->gtk_win_destroy_id && g_lx.g_signal_handler_disconnect)
		g_lx.g_signal_handler_disconnect(h->gtk_win, h->gtk_win_destroy_id);
	h->gtk_win = gw;
	h->gtk_win_destroy_id = 0;
	if (gw && g_lx.g_signal_connect_data) {
		h->gtk_win_destroy_id = g_lx.g_signal_connect_data(
			gw, "destroy", (void *) lx_gtk_win_destroyed_cb,
			h, NULL, 0);
	}
}

static void *
lx_gtk_find_focusable_child (void *widget, int depth)
{
	if (!widget || depth > 8)
		return NULL;
	if (!g_lx.gtk_container_get_type || !g_lx.g_type_check_instance_is_a
	    || !g_lx.gtk_container_get_children || !g_lx.g_list_free)
		return NULL;
	if (!g_lx.g_type_check_instance_is_a(widget, g_lx.gtk_container_get_type()))
		return NULL;
	GList *kids = g_lx.gtk_container_get_children(widget);
	void *found = NULL;
	for (GList *it = kids; it && !found; it = it->next) {
		void *child = it->data;
		if (!child)
			continue;
		if (g_lx.gtk_widget_get_visible && !g_lx.gtk_widget_get_visible(child))
			continue;
		if (g_lx.gtk_widget_get_can_focus && g_lx.gtk_widget_get_can_focus(child)) {
			found = child;
			break;
		}
		found = lx_gtk_find_focusable_child(child, depth + 1);
	}
	if (kids)
		g_lx.g_list_free(kids);
	return found;
}

static inline void *
lx_gtk_host_widget (egfx_host_t *h)
{
	return (h && h->gtk_frame) ? h->gtk_frame : (h ? h->gtk_box : NULL);
}

static void
lx_gtk_restore_emacs_focus (egfx_host_t *h)
{
	void *host_w = lx_gtk_host_widget(h);
	if (!h || !h->gtk_win || !host_w
	    || !g_lx.gtk_window_get_focus || !g_lx.gtk_widget_is_ancestor
	    || !g_lx.gtk_widget_grab_focus)
		return;
	void *foc = g_lx.gtk_window_get_focus(h->gtk_win);
	if (!foc || (foc != host_w && foc != h->gtk_box
	             && !g_lx.gtk_widget_is_ancestor(foc, host_w)))
		return;
	void *target = h->gtk_parent_fixed ? h->gtk_parent_fixed : h->gtk_win;
	g_lx.gtk_widget_grab_focus(target);
	foc = g_lx.gtk_window_get_focus(h->gtk_win);
	if (foc && (foc == host_w || foc == h->gtk_box
	            || g_lx.gtk_widget_is_ancestor(foc, host_w))
	    && g_lx.gtk_window_set_focus)
		g_lx.gtk_window_set_focus(h->gtk_win, NULL);
}

static void lx_im_ensure_hook (void);

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	lx_ensure_libs();
	lx_im_ensure_hook();
	bool wl = lx_is_wayland();
	if (!surf)
		return NULL;
	if (surf->native_container) {
		if (!egfx_host_native_container_available())
			return NULL;
		egfx_host_t *h = calloc(1, sizeof *h);
		if (!h)
			return NULL;
		h->surf = surf;
		h->wayland = wl;
		h->native_container = true;
		h->gtk_scale = 1;
		h->wake_fd = -1;
		egfx_host_fsm_init(&h->fsm);
		surf->host = h;
		atomic_init(&h->destroyed, 0);
		atomic_init(&h->visible, 0);
		atomic_init(&h->dirty, 0);
		pthread_mutex_init(&h->mu, NULL);
		pthread_mutex_init(&h->op_mu, NULL);
		lx_cond_init_monotonic(&h->cv);
		lx_cond_init_monotonic(&h->done_cv);

		lx_gtk_set_win(h, lx_find_gtk_win(NULL, 0, 0));
		h->gtk_box = g_lx.gtk_box_new(1 /* GTK_ORIENTATION_VERTICAL */, 0);
		if (!h->gtk_win || !h->gtk_box) {
			surf->host = NULL;
			egfx_host_destroy(h);
			return NULL;
		}
		g_lx.g_object_ref_sink(h->gtk_box);
		/* Wrap the provider GtkBox inside a HAS_WINDOW GtkEventBox so
		   embedded GTK3 widgets (notably WebKitWebView) see an
		   allocation of (0,0) inside their own GdkWindow origin rather
		   than inheriting EmacsFixed's (gx,gy) offset. */
		if (g_lx.gtk_event_box_new && g_lx.gtk_container_add) {
			h->gtk_frame = g_lx.gtk_event_box_new();
			if (h->gtk_frame) {
				g_lx.g_object_ref_sink(h->gtk_frame);
				g_lx.gtk_container_add(h->gtk_frame, h->gtk_box);
				g_lx.gtk_widget_show(h->gtk_box);
			}
		}
		h->gtk_z_index = surf->cfg.z_index;
		if (g_lx.g_object_set_data) {
			void *hw = lx_gtk_host_widget(h);
			if (hw)
				g_lx.g_object_set_data(hw, "egfx-host", h);
		}

		memset(&surf->gpu_desc, 0, sizeof surf->gpu_desc);
		surf->gpu_desc.api = EGFX_GPU_NONE;
		surf->gpu_ready = true;
		if (surf->vtable && surf->vtable->create) {
			surf->provider_user = surf->vtable->create(
				surf, egfx_get_host_api(), &surf->gpu_desc, surf->init_args);
			if (!surf->provider_user) {
				surf->host = NULL;
				egfx_host_destroy(h);
				return NULL;
			}
		}
		return h;
	}
	if (!egfx_host_platform_available())
		return NULL;
	egfx_host_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->surf = surf;
	h->wayland = wl;
	h->wl_scale = 1;
	h->want_scale = 1;
	h->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	egfx_host_fsm_init(&h->fsm);
	atomic_init(&h->destroyed, 0);
	atomic_init(&h->visible, 0);
	atomic_init(&h->dirty, 0);
	pthread_mutex_init(&h->mu, NULL);
	pthread_mutex_init(&h->op_mu, NULL);
	lx_cond_init_monotonic(&h->cv);
	lx_cond_init_monotonic(&h->done_cv);

	if (wl) {
		void *gw = lx_find_gtk_win(NULL, 0, 0);
		void *gs = lx_gtk_get_surface(gw);
		void *gd = lx_gtk_surface_get_display(gs);
		h->wl_dpy = gd ? g_lx.gdk_wayland_display_get_wl_display(gd) : NULL;
		h->wl_parent = lx_gtk_surface_get_wl_surface(gs);
		if (!h->wl_dpy || !h->wl_parent) goto fail;

		struct wl_event_queue *q = NULL;
		struct wl_proxy *dpy_proxy = (struct wl_proxy *) h->wl_dpy;
		void *dpy_wrap = NULL;
		if (g_lx.wl_display_create_queue && g_lx.wl_proxy_set_queue
		    && g_lx.wl_display_roundtrip_queue && g_lx.wl_event_queue_destroy) {
			q = g_lx.wl_display_create_queue(h->wl_dpy);
			if (q && g_lx.wl_proxy_create_wrapper && g_lx.wl_proxy_wrapper_destroy) {
				dpy_wrap = g_lx.wl_proxy_create_wrapper(h->wl_dpy);
				if (dpy_wrap) {
					g_lx.wl_proxy_set_queue((struct wl_proxy *) dpy_wrap, q);
					dpy_proxy = (struct wl_proxy *) dpy_wrap;
				}
			}
		}
		struct wl_proxy *reg = lx_wl_new_proxy0(
			dpy_proxy, 1, g_lx.wl_registry_iface);
		if (dpy_wrap)
			g_lx.wl_proxy_wrapper_destroy(dpy_wrap);
		if (!reg) {
			if (q)
				g_lx.wl_event_queue_destroy(q);
			goto fail;
		}
		if (q && !dpy_wrap)
			g_lx.wl_proxy_set_queue(reg, q);
		static const struct wl_registry_listener lst = { lx_wl_reg_global, lx_wl_reg_remove };
		g_lx.wl_proxy_add_listener(reg, (void (**)(void)) &lst, h);
		if (q) {
			g_lx.wl_display_roundtrip_queue(h->wl_dpy, q);
			if (h->wl_comp)
				g_lx.wl_proxy_set_queue(h->wl_comp, NULL);
			if (h->wl_subcomp)
				g_lx.wl_proxy_set_queue(h->wl_subcomp, NULL);
			g_lx.wl_proxy_destroy(reg);
			g_lx.wl_event_queue_destroy(q);
		} else {
			g_lx.wl_display_roundtrip(h->wl_dpy);
			g_lx.wl_proxy_destroy(reg);
		}
		if (!h->wl_comp || !h->wl_subcomp) goto fail;

		h->wl_surf = lx_wl_new_proxy0(h->wl_comp, 0, g_lx.wl_surface_iface);
		if (!h->wl_surf) goto fail;
		struct wl_proxy *rgn = lx_wl_new_proxy0(h->wl_comp, 1, g_lx.wl_region_iface);
		if (rgn) {
			lx_wl_set_input_region(h->wl_surf, rgn);
			lx_wl_destroy_req(rgn, 0);
		}
		h->wl_subsurf = lx_wl_get_subsurface(h->wl_subcomp, h->wl_surf, h->wl_parent);
		if (!h->wl_subsurf) goto fail;
		lx_wl_void0(h->wl_subsurf, 5); /* set_desync */
		lx_wl_void0(h->wl_surf, 6);    /* commit */
		lx_wl_void0(h->wl_parent, 6);  /* commit parent to attach subsurface */
		g_lx.wl_display_flush(h->wl_dpy);
		lx_wl_input_init(h->wl_dpy);
		lx_wl_hosts_register(h);
	}

	/* Store surf->host before starting render thread so provider create()
	   can query host->get_raw_handle(surf). */
	surf->host = h;
	if (pthread_create(&h->thread, NULL, lx_render_thread, h) != 0) {
		surf->host = NULL;
		goto fail;
	}
	h->thread_started = true;

	pthread_mutex_lock(&h->mu);
	while (!h->init_done)
		pthread_cond_wait(&h->done_cv, &h->mu);
	bool ok = h->init_ok;
	pthread_mutex_unlock(&h->mu);
	if (!ok) {
		surf->host = NULL;
		goto fail;
	}
	return h;

fail:
	egfx_host_destroy(h);
	return NULL;
}

static void *
lx_gtk_build_clip_region (int w, int hh, const egfx_rect_t *holes, int nholes)
{
	if (w <= 0 || hh <= 0 || nholes <= 0 || !holes
	    || !g_lx.cairo_region_create_rectangle
	    || !g_lx.cairo_region_subtract_rectangle
	    || !g_lx.cairo_region_destroy)
		return NULL;
	egfx_cairo_rect_t full = { 0, 0, w, hh };
	void *reg = g_lx.cairo_region_create_rectangle(&full);
	if (!reg)
		return NULL;
	for (int i = 0; i < nholes; i++) {
		int hx = (int) floor(holes[i].x);
		int hy = (int) floor(holes[i].y);
		int hw = (int) ceil(holes[i].x + holes[i].w) - hx;
		int hht = (int) ceil(holes[i].y + holes[i].h) - hy;
		if (hw > 0 && hht > 0) {
			egfx_cairo_rect_t hr = { hx, hy, hw, hht };
			g_lx.cairo_region_subtract_rectangle(reg, &hr);
		}
	}
	return reg;
}

#define LX_MAX_PENDING_HIDES 64
static int g_lx_sync_batch_depth = 0;
static int g_lx_pending_hide_count = 0;
static egfx_host_t *g_lx_pending_hides[LX_MAX_PENDING_HIDES];

static void
lx_batch_cancel_hide (egfx_host_t *h)
{
	if (!h)
		return;
	for (int i = 0; i < g_lx_pending_hide_count; i++) {
		if (g_lx_pending_hides[i] == h)
			g_lx_pending_hides[i] = NULL;
	}
}

static void
lx_batch_queue_hide (egfx_host_t *h)
{
	if (!h)
		return;
	for (int i = 0; i < g_lx_pending_hide_count; i++) {
		if (g_lx_pending_hides[i] == h)
			return;
	}
	for (int i = 0; i < g_lx_pending_hide_count; i++) {
		if (g_lx_pending_hides[i] == NULL) {
			g_lx_pending_hides[i] = h;
			return;
		}
	}
	if (g_lx_pending_hide_count < LX_MAX_PENDING_HIDES) {
		g_lx_pending_hides[g_lx_pending_hide_count++] = h;
		return;
	}
	void *host_w = lx_gtk_host_widget(h);
	if (host_w && g_lx.gtk_widget_hide)
		g_lx.gtk_widget_hide(host_w);
}

static void
lx_gtk_apply_window_occlusion (void *gwin, int w, int hh,
                               const egfx_rect_t *holes, int nholes,
                               bool update_shape)
{
	if (!gwin || !update_shape)
		return;
	if (nholes > 0 && holes && g_lx.gdk_window_shape_combine_region) {
		void *reg = lx_gtk_build_clip_region(w, hh, holes, nholes);
		if (reg) {
			g_lx.gdk_window_shape_combine_region(gwin, reg, 0, 0);
			if (g_lx.gdk_window_input_shape_combine_region)
				g_lx.gdk_window_input_shape_combine_region(gwin, reg, 0, 0);
			g_lx.cairo_region_destroy(reg);
		}
	} else if (g_lx.gdk_window_shape_combine_region) {
		g_lx.gdk_window_shape_combine_region(gwin, NULL, 0, 0);
		if (g_lx.gdk_window_input_shape_combine_region)
			g_lx.gdk_window_input_shape_combine_region(gwin, NULL, 0, 0);
	}
}

static void
lx_gtk_collect_tier_hosts (void *container, egfx_host_t **out, int *cnt, int max_cnt)
{
	if (!container || !g_lx.gtk_container_get_children || !g_lx.g_object_get_data)
		return;
	GList *kids = g_lx.gtk_container_get_children(container);
	for (GList *it = kids; it && *cnt < max_cnt; it = it->next) {
		void *w = it->data;
		if (!w)
			continue;
		egfx_host_t *sh = (egfx_host_t *) g_lx.g_object_get_data(w, "egfx-host");
		if (!sh || !sh->native_container
		    || atomic_load_explicit(&sh->destroyed, memory_order_acquire)
		    || !atomic_load_explicit(&sh->visible, memory_order_acquire))
			continue;
		out[(*cnt)++] = sh;
	}
	if (kids && g_lx.g_list_free)
		g_lx.g_list_free(kids);
}

/* Order all live visible `native_container` GdkWindows inside FIXED strictly
   by `gtk_z_index` (e.g. cover `+1` > active `0` > spare `-10`) while keeping
   every container below direct X11/Wayland GPU overlays (EGAF chrome, modal
   scrim) and sibling `EmacsFixed` child frames. */
static void
lx_gtk_restack_containers (void *fixed)
{
	if (!fixed || !g_lx.gdk_window_lower || !g_lx.gtk_widget_get_window
	    || !g_lx.gtk_container_get_children || !g_lx.g_object_get_data)
		return;
	void *fixed_win = g_lx.gtk_widget_get_window(fixed);
	void *root = g_lx.g_object_get_data(fixed, "egfx-native-layer");
	egfx_host_t *vis_hosts[128];
	int n = 0;
	if (root) {
		static const char *const tier_keys[3] = {
			"egfx-tier-top", "egfx-tier-main", "egfx-tier-bg"
		};
		for (int t = 0; t < 3; t++) {
			void *tier = g_lx.g_object_get_data(root, tier_keys[t]);
			if (tier)
				lx_gtk_collect_tier_hosts(tier, vis_hosts, &n, 128);
		}
		lx_gtk_collect_tier_hosts(root, vis_hosts, &n, 128);
	} else {
		lx_gtk_collect_tier_hosts(fixed, vis_hosts, &n, 128);
	}
	/* Stable sort descending by `gtk_z_index`; lowering from highest Z down
	   to lowest Z leaves higher-Z containers above lower-Z containers and all
	   containers below non-container siblings. */
	for (int i = 1; i < n; i++) {
		egfx_host_t *cur = vis_hosts[i];
		int j = i - 1;
		while (j >= 0 && vis_hosts[j]->gtk_z_index < cur->gtk_z_index) {
			vis_hosts[j + 1] = vis_hosts[j];
			j--;
		}
		vis_hosts[j + 1] = cur;
	}
	for (int i = 0; i < n; i++) {
		void *hw = lx_gtk_host_widget(vis_hosts[i]);
		void *gw = hw ? g_lx.gtk_widget_get_window(hw) : NULL;
		if (gw && gw != fixed_win)
			g_lx.gdk_window_lower(gw);
	}
}

static void
lx_gtk_apply_container_occlusion (egfx_host_t *h, void *fixed,
                                  int gwidth, int gheight,
                                  const egfx_rect_t *holes, int nholes,
                                  bool update_shape)
{
	if (!h || !h->gtk_box || !g_lx.gtk_widget_get_window)
		return;
	void *fixed_win = fixed ? g_lx.gtk_widget_get_window(fixed) : NULL;
	void *frame_win = h->gtk_frame ? g_lx.gtk_widget_get_window(h->gtk_frame) : NULL;
	void *box_win = g_lx.gtk_widget_get_window(h->gtk_box);
	bool applied = false;
	if (frame_win && frame_win != fixed_win) {
		lx_gtk_apply_window_occlusion(frame_win, gwidth, gheight,
		                              holes, nholes, update_shape);
		applied = true;
	}
	if (box_win && box_win != fixed_win && box_win != frame_win) {
		lx_gtk_apply_window_occlusion(box_win, gwidth, gheight,
		                              holes, nholes, update_shape);
		applied = true;
	}
	if (g_lx.gtk_container_get_children) {
		GList *kids = g_lx.gtk_container_get_children(h->gtk_box);
		for (GList *it = kids; it; it = it->next) {
			void *child = it->data;
			if (!child)
				continue;
			void *cw = g_lx.gtk_widget_get_window(child);
			if (cw && cw != fixed_win && cw != frame_win && cw != box_win) {
				lx_gtk_apply_window_occlusion(cw, gwidth, gheight,
				                              holes, nholes, update_shape);
				applied = true;
			}
		}
		if (kids && g_lx.g_list_free)
			g_lx.g_list_free(kids);
	}
	lx_gtk_restack_containers(fixed);
	/* Raise any visible sibling Emacs child-frame GdkWindows above our WebView
	   so pointer hit-testing inside the hole routes cleanly to the child frame. */
	if (nholes > 0 && fixed && g_lx.gtk_container_get_children && g_lx.gdk_window_raise) {
		GList *sibs = g_lx.gtk_container_get_children(fixed);
		for (GList *it = sibs; it; it = it->next) {
			void *sw = it->data;
			if (!sw || sw == h->gtk_box || sw == h->gtk_frame)
				continue;
			if (g_lx.gtk_widget_get_visible && !g_lx.gtk_widget_get_visible(sw))
				continue;
			const char *tn = lx_gtype_name(sw);
			if (tn && strcmp(tn, "EmacsFixed") == 0) {
				void *sgw = g_lx.gtk_widget_get_window(sw);
				if (sgw && sgw != fixed_win)
					g_lx.gdk_window_raise(sgw);
			}
		}
		if (sibs && g_lx.g_list_free)
			g_lx.g_list_free(sibs);
	}
	if (update_shape) {
		if (applied)
			h->gtk_shaped = (nholes > 0);
		if (g_lx.gtk_widget_queue_draw) {
			if (fixed)
				g_lx.gtk_widget_queue_draw(fixed);
			else
				g_lx.gtk_widget_queue_draw(lx_gtk_host_widget(h));
		}
	}
}

static void
lx_gtk_layer_destroyed_cb (void *layer, void *fixed)
{
	if (fixed && g_lx.g_object_get_data && g_lx.g_object_set_data) {
		if (g_lx.g_object_get_data(fixed, "egfx-native-layer") == layer)
			g_lx.g_object_set_data(fixed, "egfx-native-layer", NULL);
	}
}

/* Return the Z-tier GtkFixed sub-layer (`z < 0' background spare, `z == 0'
   active content, `z > 0' transition cover) inside one shared root GtkFixed
   in EmacsFixed so GTK3 Cairo draw order (`tier_bg -> tier_main -> tier_top')
   always matches `:z-index' without disturbing sibling Emacs child frames. */
static void *
lx_gtk_get_container_layer (void *fixed, int z_index)
{
	if (!fixed || !g_lx.gtk_fixed_new || !g_lx.gtk_fixed_put
	    || !g_lx.g_object_get_data || !g_lx.g_object_set_data)
		return fixed;
	void *root = g_lx.g_object_get_data(fixed, "egfx-native-layer");
	if (!root) {
		root = g_lx.gtk_fixed_new();
		if (!root)
			return fixed;
		g_lx.gtk_fixed_put(fixed, root, 0, 0);
		g_lx.gtk_widget_show(root);
		g_lx.g_object_set_data(fixed, "egfx-native-layer", root);
		if (g_lx.g_signal_connect_data)
			g_lx.g_signal_connect_data(root, "destroy",
			                           (void *) lx_gtk_layer_destroyed_cb,
			                           fixed, NULL, 0);
		static const char *const tier_keys[3] = {
			"egfx-tier-bg", "egfx-tier-main", "egfx-tier-top"
		};
		for (int i = 0; i < 3; i++) {
			void *tier = g_lx.gtk_fixed_new();
			if (tier) {
				g_lx.gtk_fixed_put(root, tier, 0, 0);
				g_lx.gtk_widget_show(tier);
				g_lx.g_object_set_data(root, tier_keys[i], tier);
			}
		}
	}
	const char *want = (z_index < 0) ? "egfx-tier-bg"
		: ((z_index > 0) ? "egfx-tier-top" : "egfx-tier-main");
	void *tier = g_lx.g_object_get_data(root, want);
	return tier ? tier : root;
}

static void
lx_gtk_queue_subtree_refresh (void *widget, int depth)
{
	if (!widget || depth > 8)
		return;
	if (g_lx.gtk_widget_queue_resize)
		g_lx.gtk_widget_queue_resize(widget);
	if (g_lx.gtk_widget_queue_draw)
		g_lx.gtk_widget_queue_draw(widget);
	if (!g_lx.gtk_container_get_type || !g_lx.g_type_check_instance_is_a
	    || !g_lx.gtk_container_get_children || !g_lx.g_list_free)
		return;
	if (!g_lx.g_type_check_instance_is_a(widget, g_lx.gtk_container_get_type()))
		return;
	GList *kids = g_lx.gtk_container_get_children(widget);
	for (GList *it = kids; it; it = it->next) {
		if (it->data)
			lx_gtk_queue_subtree_refresh(it->data, depth + 1);
	}
	if (kids)
		g_lx.g_list_free(kids);
}

static int
lx_gtk_post_map_refresh_cb (void *data)
{
	egfx_host_t *h = (egfx_host_t *) data;
	if (!h)
		return 0;
	h->gtk_remap_idle_id = 0;
	if (atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire))
		return 0;
	void *host_w = lx_gtk_host_widget(h);
	if (!host_w)
		return 0;
	bool was_nudged = h->gtk_remap_nudge;
	h->gtk_remap_nudge = false;
	if (was_nudged && g_lx.gtk_widget_set_size_request && h->gtk_w > 0 && h->gtk_h > 0) {
		g_lx.gtk_widget_set_size_request(host_w, h->gtk_w, h->gtk_h);
		if (h->gtk_box && h->gtk_box != host_w)
			g_lx.gtk_widget_set_size_request(h->gtk_box, h->gtk_w, h->gtk_h);
	}
	void *layer = g_lx.gtk_widget_get_parent ? g_lx.gtk_widget_get_parent(host_w) : NULL;
	if (layer && g_lx.gtk_widget_queue_resize)
		g_lx.gtk_widget_queue_resize(layer);
	lx_gtk_queue_subtree_refresh(host_w, 0);
	if (h->gtk_parent_fixed)
		lx_gtk_apply_container_occlusion(
			h, h->gtk_parent_fixed, h->gtk_w, h->gtk_h,
			h->last_holes, h->last_hole_count, true);
	if (was_nudged && h->surf && h->gtk_w > 0 && h->gtk_h > 0) {
		int sc = h->gtk_scale > 0 ? h->gtk_scale : 1;
		int pw = h->gtk_w * sc;
		int ph = h->gtk_h * sc;
		egfx_mutex_lock(&h->surf->mu);
		h->surf->phys_w = pw;
		h->surf->phys_h = ph;
		h->surf->scale = (double) sc;
		egfx_mutex_unlock(&h->surf->mu);
		egfx_core_resize_surface(h->surf, pw, ph, (double) sc);
	}
	return 0; /* G_SOURCE_REMOVE */
}

void
egfx_host_notify_frame_focus (egfx_host_t *h, bool focused)
{
	(void) h;
	(void) focused;
}

bool
egfx_host_configure (egfx_host_t *h,
                     const egfx_host_target_t *target,
                     const egfx_surface_config_t *cfg)
{
	if (!h || !target || !cfg || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;

	egfx_host_plan_t plan;

	if (h->native_container) {
		void *host_w = lx_gtk_host_widget(h);
		if (!h->gtk_box || !host_w)
			return false;
		/* GTK3 native containers always mount inside the top-level GtkWindow's
		   EmacsFixed, so child-frame containers shift by `(rel_x, rel_y)'. */
		egfx_host_resolved_target_t rt;
		egfx_host_resolve_target(target, true, true, &rt);
		bool vis = egfx_host_fsm_want_mapped(cfg, rt.offset_x, rt.offset_y);
		if (!vis) {
			egfx_host_fsm_evaluate(
				&h->fsm, cfg, rt.offset_x, rt.offset_y,
				h->fsm.parent_token, h->fsm.scale_x, h->fsm.scale_y, &plan);
			if (h->gtk_remap_idle_id && g_lx.g_source_remove) {
				g_lx.g_source_remove(h->gtk_remap_idle_id);
				h->gtk_remap_idle_id = 0;
			}
			h->gtk_remap_nudge = false;
			bool was_shown = (atomic_load_explicit(&h->visible, memory_order_acquire) != 0)
				|| (!g_lx.gtk_widget_get_visible || g_lx.gtk_widget_get_visible(host_w));
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			h->last_hole_count = 0;
			lx_gtk_restore_emacs_focus(h);
			if (was_shown) {
				if (g_lx_sync_batch_depth > 0)
					lx_batch_queue_hide(h);
				else
					g_lx.gtk_widget_hide(host_w);
			}
			egfx_host_fsm_commit(&h->fsm, &plan);
			return true;
		}
		lx_batch_cancel_hide(h);
		void *gw = lx_find_gtk_win(rt.lookup_title, rt.lookup_content_w, rt.lookup_content_h);
		void *fixed = gw ? lx_find_gtk_fixed(gw) : NULL;
		if (!gw || !fixed)
			return false;
		void *layer = lx_gtk_get_container_layer(fixed, cfg->z_index);
		void *gs = lx_gtk_get_surface(gw);
		int sc = gs ? lx_gtk_surface_get_scale(gs) : 1;
		if (sc < 1) sc = 1;

		egfx_host_fsm_evaluate(
			&h->fsm, cfg, rt.offset_x, rt.offset_y,
			(uintptr_t) layer, (double) sc, (double) sc, &plan);

		int gx = (int) llround(plan.vx1);
		int gy = (int) llround(plan.vy1);
		int gwidth = (int) llround(plan.vw);
		int gheight = (int) llround(plan.vh);
		if (gwidth < 1) gwidth = 1;
		if (gheight < 1) gheight = 1;

		bool was_vis = (plan.prev_state == EGFX_HOST_STATE_MAPPED)
			&& (atomic_load_explicit(&h->visible, memory_order_acquire) != 0)
			&& (!g_lx.gtk_widget_get_visible || g_lx.gtk_widget_get_visible(host_w));
		bool z_changed = !h->gtk_has_z
			|| (h->gtk_z_index != cfg->z_index)
			|| ((plan.dirty & EGFX_HDIRTY_Z) != 0);
		h->gtk_z_index = cfg->z_index;
		h->gtk_has_z = true;
		void *cur_parent = g_lx.gtk_widget_get_parent
			? g_lx.gtk_widget_get_parent(host_w) : NULL;
		if (cur_parent != layer) {
			if (cur_parent && g_lx.gtk_container_remove)
				g_lx.gtk_container_remove(cur_parent, host_w);
			g_lx.gtk_fixed_put(layer, host_w, gx, gy);
		} else if (gx != h->gtk_x || gy != h->gtk_y || ((plan.dirty & EGFX_HDIRTY_POS) != 0)) {
			g_lx.gtk_fixed_move(layer, host_w, gx, gy);
		}
		bool size_changed = (gwidth != h->gtk_w || gheight != h->gtk_h || sc != h->gtk_scale)
			|| ((plan.dirty & (EGFX_HDIRTY_SIZE | EGFX_HDIRTY_CLIP)) != 0);

		/* Under Wayland + WebKitGTK, remapping any hidden container whose size
		   or parent allocation changed while unmapped (e.g. Vertico minibuffer
		   opened then closed, `emacs-gfx#14') can leave the WebProcess backing
		   store stuck at the old height.  Map at `gheight - 1' and restore
		   `gheight' + recursive subtree resize on the next GLib idle tick so
		   WebKitGTK always observes a genuine post-map size-allocate. */
		bool do_post_map_nudge = h->wayland && !was_vis
			&& g_lx.g_idle_add != NULL && gheight > 2;
		if (h->gtk_remap_idle_id && g_lx.g_source_remove) {
			g_lx.g_source_remove(h->gtk_remap_idle_id);
			h->gtk_remap_idle_id = 0;
		}
		h->gtk_remap_nudge = do_post_map_nudge;

		int req_h = do_post_map_nudge ? (gheight - 1) : gheight;
		if (do_post_map_nudge || size_changed || cur_parent != layer || !was_vis) {
			g_lx.gtk_widget_set_size_request(host_w, gwidth, req_h);
			if (h->gtk_box && h->gtk_box != host_w)
				g_lx.gtk_widget_set_size_request(h->gtk_box, gwidth, req_h);
		}

		bool holes_same = ((plan.dirty & EGFX_HDIRTY_HOLES) == 0)
			&& (cfg->hole_count == h->last_hole_count);
		h->last_hole_count = cfg->hole_count;
		if (cfg->hole_count > 0)
			memcpy(h->last_holes, cfg->holes,
			       (size_t) cfg->hole_count * sizeof(egfx_rect_t));

		lx_gtk_set_win(h, gw);
		h->gtk_parent_fixed = fixed;
		h->gtk_x = gx;
		h->gtk_y = gy;
		h->gtk_w = gwidth;
		h->gtk_h = gheight;
		h->gtk_scale = sc;
		atomic_store_explicit(&h->visible, 1, memory_order_release);
		if (h->gtk_frame)
			g_lx.gtk_widget_show(h->gtk_box);
		g_lx.gtk_widget_show(host_w);

		if (h->wayland && !was_vis && g_lx.g_idle_add)
			h->gtk_remap_idle_id = g_lx.g_idle_add(lx_gtk_post_map_refresh_cb, h);

		bool need_shape = !holes_same || size_changed || cur_parent != layer
			|| !was_vis || (cfg->hole_count > 0 && !h->gtk_shaped);
		if (need_shape || z_changed)
			lx_gtk_apply_container_occlusion(h, fixed, gwidth, gheight,
			                                 cfg->holes, cfg->hole_count, need_shape);

		egfx_host_fsm_commit(&h->fsm, &plan);
		if (h->surf && (size_changed || cur_parent != layer)) {
			int pw = gwidth * sc;
			int ph = gheight * sc;
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = pw;
			h->surf->phys_h = ph;
			h->surf->scale = (double) sc;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_core_resize_surface(h->surf, pw, ph, (double) sc);
		}
		return true;
	}

	/* Linux GPU host (X11, PGTK-on-X11, and Wayland wl_subsurface):
	   - Wayland (`force_toplevel_container = true') attaches `wl_subsurface'
	     to the top-level `wl_surface' shifted by `(rt.offset_x, rt.offset_y)'.
	   - PGTK-on-X11 (`embedded_in_parent = true') attaches X11 `x_clip' to the
	     top-level `GtkWindow' XID shifted by `(rt.offset_x, rt.offset_y)' plus
	     `EmacsFixed' origin (`emacs-gfx#15').
	   - Classic X11 (`embedded_in_parent = false') attaches X11 `x_clip'
	     directly to the frame's own 32-bit `EmacsFixed' XID at `(0, 0)'. */
	egfx_host_resolved_target_t rt;
	egfx_host_resolve_target(target, true, h->wayland, &rt);

	if (!egfx_host_fsm_want_mapped(cfg, rt.offset_x, rt.offset_y)) {
		egfx_host_fsm_evaluate(
			&h->fsm, cfg, rt.offset_x, rt.offset_y,
			h->fsm.parent_token, h->fsm.scale_x, h->fsm.scale_y, &plan);
		h->last_pointer_mode = cfg->pointer_mode;
		h->last_keyboard_mode = cfg->keyboard_mode;
		h->last_pacing = cfg->pacing;
		h->last_fps = cfg->max_fps;
		if (plan.dirty == EGFX_HDIRTY_NONE && !h->last_vis)
			return true;

		bool was_vis = h->last_vis;
		h->last_vis = false;
		egfx_host_set_ime_spot(h, false, 0.0, 0.0, 0.0, 0.0);
		if (h->wayland) {
			lx_wl_apply_input_region(
				h, false, 0, 0, cfg->pointer_mode, 0.0, NULL, 0);
			if (was_vis)
				lx_wl_restack_parent(h->wl_parent, h->wl_dpy);
			else if (h->wl_dpy)
				g_lx.wl_display_flush(h->wl_dpy);
		}
		egfx_host_fsm_commit(&h->fsm, &plan);
		atomic_store_explicit(&h->visible, 0, memory_order_release);
		pthread_mutex_lock(&h->mu);
		h->want_vis = false;
		h->want_pointer_mode = cfg->pointer_mode;
		h->want_keyboard_mode = cfg->keyboard_mode;
		h->want_pacing = cfg->pacing;
		h->want_fps = cfg->max_fps;
		h->geom_dirty = true;
		lx_wake_thread(h);
		pthread_mutex_unlock(&h->mu);
		return true;
	}

	Window explicit_xid = (!h->wayland
	                       && rt.lookup_window_id > 0
	                       && rt.lookup_window_id <= 0xFFFFFFFFULL)
		? (Window) rt.lookup_window_id : 0;
	Window target_xid = explicit_xid;
	int sc = 1;
	int32_t fixed_ox = 0, fixed_oy = 0;
	struct wl_proxy *target_wl_parent = h->wl_parent;
	void *wl_gw = NULL;
	int wl_eff_z = (target->is_child ? 1000000 : 0) + cfg->z_index;

	if (!h->wayland) {
		void *gw = lx_find_gtk_win(rt.lookup_title, rt.lookup_content_w, rt.lookup_content_h);
		h->top_gtk_win = target->is_child
			? lx_find_gtk_win(target->top_title_hint, target->top_content_w, target->top_content_h)
			: gw;
		void *gs = lx_gtk_get_surface(gw);
		if (gs) {
			sc = lx_gtk_surface_get_scale(gs);
			if (!target_xid) {
				target_xid = lx_gtk_surface_get_xid(gs);
				/* `target_xid' is the outer GtkWindow X11 surface (e.g.
				   `emacs-pgtk' running on X11/XWayland), so shift by
				   `EmacsFixed''s origin inside `GtkWindow' (`menubar'/`toolbar'). */
				lx_wl_fixed_origin(gw, &fixed_ox, &fixed_oy);
			}
		} else {
			const char *gsc = getenv("GDK_SCALE");
			if (gsc && gsc[0]) {
				int v = atoi(gsc);
				if (v >= 1 && v <= 4) sc = v;
			}
		}
		if (!target_xid)
			return false;
	} else {
		wl_gw = lx_find_gtk_win(rt.lookup_title, rt.lookup_content_w, rt.lookup_content_h);
		h->top_gtk_win = wl_gw;
		void *gs = lx_gtk_get_surface(wl_gw);
		struct wl_proxy *wp = lx_gtk_surface_get_wl_surface(gs);
		if (wp)
			target_wl_parent = wp;
		if (!target_wl_parent)
			return false;
		if (gs && h->wl_compositor_version >= 3)
			sc = lx_gtk_surface_get_scale(gs);
		lx_wl_fixed_origin(wl_gw, &fixed_ox, &fixed_oy);
	}
	if (sc < 1) sc = 1;

	double eff_off_x = rt.offset_x + (h->wayland ? 0.0 : (double) fixed_ox);
	double eff_off_y = rt.offset_y + (h->wayland ? 0.0 : (double) fixed_oy);
	uintptr_t parent_tok = h->wayland ? (uintptr_t) target_wl_parent : (uintptr_t) target_xid;

	egfx_host_fsm_evaluate(
		&h->fsm, cfg, eff_off_x, eff_off_y,
		parent_tok, (double) sc, (double) sc, &plan);
	if (!plan.want_mapped)
		return true;

	int32_t card_x = (int32_t) llround(plan.x);
	int32_t card_y = (int32_t) llround(plan.y);
	int32_t card_w = (int32_t) llround(plan.w);
	int32_t card_h = (int32_t) llround(plan.h);
	if (card_w < 1) card_w = 1;
	if (card_h < 1) card_h = 1;

	int32_t wl_x = 0, wl_y = 0, wl_lw = 0, wl_lh = 0;
	int32_t wl_pos_x = 0, wl_pos_y = 0;
	if (h->wayland) {
		int32_t clip_x1 = (int32_t) llround(plan.cx);
		int32_t clip_y1 = (int32_t) llround(plan.cy);
		int32_t clip_x2 = (int32_t) llround(plan.cx + plan.cw);
		int32_t clip_y2 = (int32_t) llround(plan.cy + plan.ch);
		wl_x = card_x > clip_x1 ? card_x : clip_x1;
		wl_y = card_y > clip_y1 ? card_y : clip_y1;
		int32_t wl_x2 = (card_x + card_w) < clip_x2 ? (card_x + card_w) : clip_x2;
		int32_t wl_y2 = (card_y + card_h) < clip_y2 ? (card_y + card_h) : clip_y2;
		wl_lw = wl_x2 - wl_x;
		wl_lh = wl_y2 - wl_y;
		if (wl_lw <= 0 || wl_lh <= 0)
			return true;
		wl_pos_x = fixed_ox + wl_x;
		wl_pos_y = fixed_oy + wl_y;
	}

	int n_cx = h->wayland ? (int) wl_x * sc : plan.phys_vx;
	int n_cy = h->wayland ? (int) wl_y * sc : plan.phys_vy;
	int n_cw = h->wayland ? (int) wl_lw * sc : plan.phys_vw;
	int n_ch = h->wayland ? (int) wl_lh * sc : plan.phys_vh;
	int n_rx = h->wayland ? (int) (card_x - wl_x) * sc : plan.phys_rel_x;
	int n_ry = h->wayland ? (int) (card_y - wl_y) * sc : plan.phys_rel_y;
	int n_w  = h->wayland ? (int) card_w * sc : plan.phys_w;
	int n_h  = h->wayland ? (int) card_h * sc : plan.phys_h;
	if (n_w < sc) n_w = sc;
	if (n_h < sc) n_h = sc;

	bool wl_extra_same = !h->wayland
		|| (h->last_wl_x == wl_pos_x
		    && h->last_wl_y == wl_pos_y
		    && h->last_wl_lw == wl_lw
		    && h->last_wl_lh == wl_lh
		    && h->last_wl_parent == target_wl_parent
		    && h->last_wl_eff_z == wl_eff_z);
	if (plan.dirty == EGFX_HDIRTY_NONE && h->last_vis && wl_extra_same)
		return true;

	bool wl_parent_changed = false;
	bool wl_stack_dirty = false;
	bool wl_region_dirty = false;
	if (h->wayland) {
		if (target_wl_parent && target_wl_parent != h->wl_parent && h->wl_subcomp) {
			if (h->wl_subsurf) {
				lx_wl_destroy_req(h->wl_subsurf, 0);
				h->wl_subsurf = NULL;
			}
			h->wl_parent = target_wl_parent;
			h->wl_subsurf = lx_wl_get_subsurface(h->wl_subcomp, h->wl_surf, h->wl_parent);
			if (h->wl_subsurf)
				lx_wl_void0(h->wl_subsurf, 5); /* set_desync */
			wl_parent_changed = true;
			wl_stack_dirty = true;
		}
		if ((plan.dirty & (EGFX_HDIRTY_VISIBILITY | EGFX_HDIRTY_Z | EGFX_HDIRTY_PARENT)) != 0
		    || !h->last_vis || h->last_wl_eff_z != wl_eff_z)
			wl_stack_dirty = true;
		if ((plan.dirty & (EGFX_HDIRTY_VISIBILITY | EGFX_HDIRTY_CLIP
		                   | EGFX_HDIRTY_INPUT | EGFX_HDIRTY_HOLES)) != 0
		    || !h->last_vis
		    || h->last_wl_lw != wl_lw || h->last_wl_lh != wl_lh
		    || h->last_right_hit_inset != cfg->right_hit_inset)
			wl_region_dirty = true;

		if (h->wl_subsurf
		    && (wl_parent_changed || !h->last_vis
		        || ((plan.dirty & (EGFX_HDIRTY_POS | EGFX_HDIRTY_VISIBILITY)) != 0)
		        || h->last_wl_x != wl_pos_x || h->last_wl_y != wl_pos_y)) {
			lx_wl_set_position(h->wl_subsurf, wl_pos_x, wl_pos_y);
		}
		if (wl_region_dirty) {
			lx_wl_apply_input_region(
				h, true, wl_lw, wl_lh, cfg->pointer_mode,
				cfg->right_hit_inset, cfg->holes, cfg->hole_count);
		}
		if (wl_gw && cfg->pointer_mode == EGFX_POINTER_HOVER)
			lx_wl_ensure_hover_observer(wl_gw);
		h->wl_sub_ox = (double) (wl_x - card_x);
		h->wl_sub_oy = (double) (wl_y - card_y);
	}

	h->has_last_cfg = true;
	h->last_vis = true;
	h->last_x_parent = target_xid;
	h->last_cx = n_cx; h->last_cy = n_cy;
	h->last_cw = n_cw; h->last_ch = n_ch;
	h->last_rx = n_rx; h->last_ry = n_ry;
	h->last_w = n_w;   h->last_h = n_h;
	h->last_scale = sc;
	h->last_wl_x = wl_pos_x; h->last_wl_y = wl_pos_y;
	h->last_wl_lw = wl_lw;   h->last_wl_lh = wl_lh;
	h->last_wl_parent = h->wl_parent;
	h->last_wl_eff_z = wl_eff_z;
	h->last_right_hit_inset = cfg->right_hit_inset;
	h->last_pointer_mode = cfg->pointer_mode;
	h->last_keyboard_mode = cfg->keyboard_mode;
	h->last_pacing = cfg->pacing;
	h->last_fps = cfg->max_fps;
	h->last_corner_radius = cfg->corner_radius;
	h->last_hole_count = cfg->hole_count;
	if (cfg->hole_count > 0)
		memcpy(h->last_holes, cfg->holes, (size_t) cfg->hole_count * sizeof(egfx_rect_t));

	if (h->wayland) {
		if (wl_stack_dirty)
			lx_wl_restack_parent(h->wl_parent, h->wl_dpy);
		else if (h->wl_parent) {
			lx_wl_void0(h->wl_parent, 6);
			g_lx.wl_display_flush(h->wl_dpy);
		} else if (wl_region_dirty && h->wl_dpy) {
			g_lx.wl_display_flush(h->wl_dpy);
		}
	}

	egfx_host_fsm_commit(&h->fsm, &plan);
	atomic_store_explicit(&h->visible, 1, memory_order_release);
	pthread_mutex_lock(&h->mu);
	h->want_vis = true;
	h->want_x_parent = target_xid;
	h->want_cx = n_cx; h->want_cy = n_cy;
	h->want_cw = n_cw; h->want_ch = n_ch;
	h->want_rx = n_rx; h->want_ry = n_ry;
	h->want_w  = n_w;  h->want_h  = n_h;
	h->want_scale = sc;
	h->want_pointer_mode = cfg->pointer_mode;
	h->want_keyboard_mode = cfg->keyboard_mode;
	h->want_pacing = cfg->pacing;
	h->want_fps = cfg->max_fps;
	h->want_corner_radius = cfg->corner_radius;
	h->want_right_hit_inset = cfg->right_hit_inset;
	h->want_hole_count = cfg->hole_count;
	if (cfg->hole_count > 0)
		memcpy(h->want_holes, cfg->holes, (size_t) cfg->hole_count * sizeof(egfx_rect_t));
	h->geom_dirty = true;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	lx_wake_thread(h);
	pthread_mutex_unlock(&h->mu);
	return true;
}

void
egfx_host_present_sync (egfx_host_t *h)
{
	if (!h || h->native_container || !h->surf || !h->thread_started
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire))
		return;
	if (pthread_equal(pthread_self(), h->thread)) {
		egfx_host_request_redraw(h);
		return;
	}
	uint64_t prev_frames = atomic_load_explicit(&h->surf->frames, memory_order_acquire);
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	pthread_mutex_lock(&h->mu);
	lx_wake_thread(h);
	struct timespec until;
	clock_gettime(CLOCK_MONOTONIC, &until);
	until.tv_nsec += 24000000L;
	if (until.tv_nsec >= 1000000000L) {
		until.tv_sec += 1;
		until.tv_nsec -= 1000000000L;
	}
	while (!atomic_load_explicit(&h->destroyed, memory_order_acquire)
	       && atomic_load_explicit(&h->visible, memory_order_acquire)
	       && atomic_load_explicit(&h->surf->frames, memory_order_acquire) <= prev_frames) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT)
			break;
	}
	pthread_mutex_unlock(&h->mu);
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	pthread_mutex_lock(&h->mu);
	lx_wake_thread(h);
	pthread_mutex_unlock(&h->mu);
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (h->native_container)
		return fn(ctx);
	if (!h->thread_started)
		return false;
	if (pthread_equal(pthread_self(), h->thread))
		return fn(ctx);

	pthread_mutex_lock(&h->op_mu);
	lx_gpu_op_t *op = calloc(1, sizeof *op);
	if (!op) {
		pthread_mutex_unlock(&h->op_mu);
		return false;
	}
	op->fn = fn;
	op->ctx = ctx;
	op->refcount = 2;

	pthread_mutex_lock(&h->mu);
	if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		pthread_mutex_unlock(&h->mu);
		free(op);
		pthread_mutex_unlock(&h->op_mu);
		return false;
	}
	h->pending_gpu_op = op;
	lx_wake_thread(h);
	struct timespec until;
	clock_gettime(CLOCK_MONOTONIC, &until);
	until.tv_sec += 3;
	while (!op->done && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT) {
			if (!op->started) {
				op->cancelled = true;
				if (h->pending_gpu_op == op) {
					h->pending_gpu_op = NULL;
					op->refcount--;
				}
				break;
			}
			until.tv_sec += 3;
		}
	}
	bool ok = op->done && op->ok;
	bool should_free = (--op->refcount == 0);
	pthread_mutex_unlock(&h->mu);
	if (should_free)
		free(op);
	pthread_mutex_unlock(&h->op_mu);
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->thread_started || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (pthread_equal(pthread_self(), h->thread))
		return egfx_core_grab_rgba(h->surf, w, h_px, dst_rgba);

	size_t bytes = (size_t) w * (size_t) h_px * 4u;
	pthread_mutex_lock(&h->op_mu);
	lx_grab_op_t *op = calloc(1, sizeof *op);
	if (!op) {
		pthread_mutex_unlock(&h->op_mu);
		return false;
	}
	op->w = w;
	op->h = h_px;
	op->buf = malloc(bytes);
	if (!op->buf) {
		free(op);
		pthread_mutex_unlock(&h->op_mu);
		return false;
	}
	op->refcount = 2;

	pthread_mutex_lock(&h->mu);
	if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		pthread_mutex_unlock(&h->mu);
		free(op->buf);
		free(op);
		pthread_mutex_unlock(&h->op_mu);
		return false;
	}
	h->pending_grab_op = op;
	lx_wake_thread(h);
	struct timespec until;
	clock_gettime(CLOCK_MONOTONIC, &until);
	until.tv_sec += 3;
	while (!op->done && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT) {
			op->cancelled = true;
			if (h->pending_grab_op == op) {
				h->pending_grab_op = NULL;
				op->refcount--;
			}
			break;
		}
	}
	bool ok = op->done && op->ok;
	if (ok)
		memcpy(dst_rgba, op->buf, bytes);
	bool should_free = (--op->refcount == 0);
	pthread_mutex_unlock(&h->mu);
	if (should_free) {
		free(op->buf);
		free(op);
	}
	pthread_mutex_unlock(&h->op_mu);
	return ok;
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	memset(out, 0, sizeof *out);
	if (h->native_container) {
		out->platform = EGFX_PLATFORM_GTK;
		out->handle.gtk.gtk_widget = h->gtk_box;
		out->handle.gtk.gtk_window = h->gtk_win;
	} else if (h->wayland) {
		out->platform = EGFX_PLATFORM_WAYLAND;
		out->handle.wayland.wl_display = h->wl_dpy;
		out->handle.wayland.wl_surface = h->wl_surf;
	} else {
		out->platform = EGFX_PLATFORM_X11;
		out->handle.x11.display = h->xdpy;
		out->handle.x11.window = h->x_win;
	}
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h) return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	egfx_host_set_ime_spot(h, false, 0.0, 0.0, 0.0, 0.0);
	if (h->native_container) {
		lx_batch_cancel_hide(h);
		if (h->gtk_remap_idle_id && g_lx.g_source_remove) {
			g_lx.g_source_remove(h->gtk_remap_idle_id);
			h->gtk_remap_idle_id = 0;
		}
		h->gtk_remap_nudge = false;
		lx_gtk_restore_emacs_focus(h);
		void *host_w = lx_gtk_host_widget(h);
		if (host_w) {
			if (g_lx.g_object_set_data)
				g_lx.g_object_set_data(host_w, "egfx-host", NULL);
			if (g_lx.gtk_widget_hide)
				g_lx.gtk_widget_hide(host_w);
		}
		if (h->surf && h->surf->vtable && h->surf->vtable->destroy
		    && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		if (h->gtk_frame) {
			void *par = g_lx.gtk_widget_get_parent
				? g_lx.gtk_widget_get_parent(h->gtk_frame) : NULL;
			if (par && g_lx.gtk_container_remove)
				g_lx.gtk_container_remove(par, h->gtk_frame);
			if (g_lx.gtk_widget_destroy)
				g_lx.gtk_widget_destroy(h->gtk_frame);
			if (g_lx.g_object_unref)
				g_lx.g_object_unref(h->gtk_frame);
			h->gtk_frame = NULL;
		}
		if (h->gtk_box) {
			void *par = g_lx.gtk_widget_get_parent
				? g_lx.gtk_widget_get_parent(h->gtk_box) : NULL;
			if (par && g_lx.gtk_container_remove)
				g_lx.gtk_container_remove(par, h->gtk_box);
			if (g_lx.gtk_widget_destroy)
				g_lx.gtk_widget_destroy(h->gtk_box);
			if (g_lx.g_object_unref)
				g_lx.g_object_unref(h->gtk_box);
			h->gtk_box = NULL;
		}
		h->gtk_parent_fixed = NULL;
		lx_gtk_set_win(h, NULL);
	}
	pthread_mutex_lock(&h->mu);
	lx_wake_thread(h);
	pthread_cond_broadcast(&h->cv);
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (h->thread_started) {
		pthread_join(h->thread, NULL);
		h->thread_started = false;
	}
	if (h->wake_fd >= 0) {
		close(h->wake_fd);
		h->wake_fd = -1;
	}
	if (h->wayland && !h->native_container)
		lx_wl_hosts_unregister(h);
	if (h->wl_subsurf) lx_wl_destroy_req(h->wl_subsurf, 0);
	if (h->wl_surf)    lx_wl_destroy_req(h->wl_surf, 0);
	if (h->wl_subcomp) lx_wl_destroy_req(h->wl_subcomp, 0);
	if (h->wl_comp)    g_lx.wl_proxy_destroy(h->wl_comp);
	if (h->wl_dpy)     g_lx.wl_display_flush(h->wl_dpy);
	pthread_cond_destroy(&h->done_cv);
	pthread_cond_destroy(&h->cv);
	pthread_mutex_destroy(&h->op_mu);
	pthread_mutex_destroy(&h->mu);
	free(h);
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	bool changed = false;
	pthread_mutex_lock(&h->mu);
	if (h->want_cursor_kind != cursor_kind) {
		h->want_cursor_kind = cursor_kind;
		changed = true;
		if (!h->wayland)
			lx_wake_thread(h);
	}
	pthread_mutex_unlock(&h->mu);
	if (changed && h->wayland && g_wl.focus_host == h && g_wl.enter_serial != 0)
		lx_wl_apply_cursor(h, g_wl.enter_serial);
}

typedef struct {
	egfx_host_t *h;
	bool focused;
} lx_focus_req_t;

static bool
lx_set_focus_cb (void *arg)
{
	lx_focus_req_t *req = (lx_focus_req_t *) arg;
	egfx_host_t *h = req->h;
	if (!h || !h->xdpy || !g_lx.XSetInputFocus)
		return false;
	if (req->focused) {
		if (!h->x_win || !atomic_load_explicit(&h->visible, memory_order_acquire))
			return false;
		egfx_gamepad_mark_focused(h->surf);
		g_lx.XSetInputFocus(h->xdpy, h->x_win, LX_REVERT_PARENT, 0UL);
		if (g_lx.XFlush) g_lx.XFlush(h->xdpy);
		return true;
	}
	if (h->x_parent) {
		if (g_lx.XGetInputFocus) {
			Window cur = 0;
			int rev = 0;
			g_lx.XGetInputFocus(h->xdpy, &cur, &rev);
			if (cur != h->x_win)
				return true;
		}
		g_lx.XSetInputFocus(h->xdpy, h->x_parent, LX_REVERT_PARENT, 0UL);
		if (g_lx.XFlush) g_lx.XFlush(h->xdpy);
		return true;
	}
	return false;
}

bool
egfx_host_set_focus (egfx_host_t *h, bool focused)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (h->native_container) {
		if (!h->gtk_box)
			return false;
		if (!focused) {
			lx_gtk_restore_emacs_focus(h);
			return true;
		}
		if (!atomic_load_explicit(&h->visible, memory_order_acquire)
		    || !h->gtk_win || !g_lx.gtk_widget_grab_focus)
			return false;
		if (g_lx.gtk_window_is_active && !g_lx.gtk_window_is_active(h->gtk_win))
			return false;
		void *target = lx_gtk_find_focusable_child(h->gtk_box, 0);
		if (!target)
			target = h->gtk_box;
		g_lx.gtk_widget_grab_focus(target);
		if (g_lx.gtk_window_get_focus && g_lx.gtk_widget_is_ancestor) {
			void *foc = g_lx.gtk_window_get_focus(h->gtk_win);
			return foc == h->gtk_box
				|| (foc && g_lx.gtk_widget_is_ancestor(foc, h->gtk_box));
		}
		return true;
	}
	lx_focus_req_t req = { h, focused };
	return egfx_host_run_on_gpu(h, lx_set_focus_cb, &req);
}

/* -------------------------------------------------------------------------
   GTK3 `GtkIMMulticontext' cursor-spot coordination for EGAF `egaf-editable'
   (including floating `no-accept-focus' child-frames such as Browser Hub
   Bookmarks, Find Bar, and Command Palette on Wayland & X11 PGTK, #30).
   ------------------------------------------------------------------------- */

#define LX_IM_CWIN_DETACHED ((void *) (uintptr_t) 1)

typedef struct {
	bool attempted;
	bool hooked;
	lx_gtk_im_vtable_t orig;
	void *emacs_ctx;
	egfx_host_t *owner;
	void *owner_gw;
	bool active;
	int x, y, w, h;
	bool has_pushed;
	egfx_cairo_rect_t last_pushed;
} lx_im_spot_state_t;

static lx_im_spot_state_t g_lx_im;

static void
lx_im_ctx_weak_notify (void *data, void *where_the_object_was)
{
	(void) data;
	if (g_lx_im.emacs_ctx == where_the_object_was) {
		g_lx_im.emacs_ctx = NULL;
		g_lx_im.has_pushed = false;
	}
}

static void
lx_im_remember_emacs_ctx (void *ctx)
{
	if (!ctx || g_lx_im.emacs_ctx == ctx)
		return;
	if (g_lx_im.emacs_ctx && g_lx.g_object_weak_unref)
		g_lx.g_object_weak_unref(g_lx_im.emacs_ctx, lx_im_ctx_weak_notify, NULL);
	g_lx_im.emacs_ctx = ctx;
	g_lx_im.has_pushed = false;
	if (g_lx.g_object_weak_ref)
		g_lx.g_object_weak_ref(ctx, lx_im_ctx_weak_notify, NULL);
}

static bool
lx_im_match_emacs_ctx (void *ctx, void *ev_gdk_win, egfx_cairo_rect_t *out_rect)
{
	if (!ctx || g_lx.is_gtk4 || !g_lx.gtk_widget_get_window
	    || !g_lx.g_object_get_data || !g_lx.g_object_set_data)
		return false;
	void *gw = g_lx_im.owner_gw ? g_lx_im.owner_gw : lx_find_gtk_win(NULL, 0, 0);
	if (!gw)
		return false;
	void *fixed = lx_find_gtk_fixed(gw);
	/* Never intercept WebKitGTK's own `EgfxWebKitIMContext' when a native
	   container child widget currently owns GTK focus inside `gw'. */
	if (g_lx.gtk_window_get_focus) {
		void *foc = g_lx.gtk_window_get_focus(gw);
		if (foc && foc != gw && foc != fixed)
			return false;
	}
	void *gw_gwin = g_lx.gtk_widget_get_window(gw);
	void *fixed_gwin = fixed ? g_lx.gtk_widget_get_window(fixed) : NULL;
	if (!gw_gwin && !fixed_gwin)
		return false;

	void *raw_cwin = g_lx.g_object_get_data(ctx, "egfx-im-cwin");
	if (raw_cwin == LX_IM_CWIN_DETACHED)
		return false;
	if (raw_cwin != NULL) {
		if (raw_cwin != fixed_gwin && raw_cwin != gw_gwin)
			return false;
	} else {
		/* `set_client_window' ran at Emacs startup before `egfx-core.so'
		   was loaded; bind it once verified on Emacs's frame GdkWindow. */
		if (ev_gdk_win && ev_gdk_win != gw_gwin && ev_gdk_win != fixed_gwin)
			return false;
		raw_cwin = fixed_gwin ? fixed_gwin : gw_gwin;
		g_lx.g_object_set_data(ctx, "egfx-im-cwin", raw_cwin);
	}

	lx_im_remember_emacs_ctx(ctx);
	if (out_rect) {
		int off_x = 0, off_y = 0;
		if (raw_cwin == gw_gwin && (!fixed_gwin || fixed_gwin == gw_gwin)) {
			int32_t fox = 0, foy = 0;
			lx_wl_fixed_origin(gw, &fox, &foy);
			off_x = (int) fox;
			off_y = (int) foy;
		}
		out_rect->x = g_lx_im.x + off_x;
		out_rect->y = g_lx_im.y + off_y;
		out_rect->width  = g_lx_im.w > 0 ? g_lx_im.w : 2;
		out_rect->height = g_lx_im.h > 0 ? g_lx_im.h : 18;
	}
	return true;
}

static void
lx_im_push_spot_now (void *ctx, bool force)
{
	if (!g_lx_im.active || !ctx || !g_lx_im.orig.set_cursor_location)
		return;
	egfx_cairo_rect_t r = { 0, 0, 2, 18 };
	if (!lx_im_match_emacs_ctx(ctx, NULL, &r))
		return;
	if (!force && g_lx_im.has_pushed
	    && g_lx_im.last_pushed.x == r.x
	    && g_lx_im.last_pushed.y == r.y
	    && g_lx_im.last_pushed.width == r.width
	    && g_lx_im.last_pushed.height == r.height)
		return;
	g_lx_im.has_pushed = true;
	g_lx_im.last_pushed = r;
	g_lx_im.orig.set_cursor_location(ctx, &r);
}

static void
lx_im_hook_set_client_window (void *ctx, void *window)
{
	if (ctx && g_lx.g_object_set_data)
		g_lx.g_object_set_data(ctx, "egfx-im-cwin",
		                       window ? window : LX_IM_CWIN_DETACHED);
	if (g_lx_im.orig.set_client_window)
		g_lx_im.orig.set_client_window(ctx, window);
	if (window && g_lx_im.active)
		lx_im_push_spot_now(ctx, true);
}

static int
lx_im_hook_filter_keypress (void *ctx, void *event)
{
	if (g_lx_im.active && ctx) {
		void *ev_win = event ? ((lx_gdk_event_motion_t *) event)->window : NULL;
		egfx_cairo_rect_t r = { 0, 0, 2, 18 };
		if (lx_im_match_emacs_ctx(ctx, ev_win, &r)) {
			if (!g_lx_im.has_pushed
			    || g_lx_im.last_pushed.x != r.x
			    || g_lx_im.last_pushed.y != r.y
			    || g_lx_im.last_pushed.width != r.width
			    || g_lx_im.last_pushed.height != r.height) {
				g_lx_im.has_pushed = true;
				g_lx_im.last_pushed = r;
				if (g_lx_im.orig.set_cursor_location)
					g_lx_im.orig.set_cursor_location(ctx, &r);
			}
		}
	}
	return g_lx_im.orig.filter_keypress ? g_lx_im.orig.filter_keypress(ctx, event) : 0;
}

static void
lx_im_hook_focus_in (void *ctx)
{
	if (g_lx_im.orig.focus_in)
		g_lx_im.orig.focus_in(ctx);
	if (g_lx_im.active)
		lx_im_push_spot_now(ctx, true);
}

static void
lx_im_emit_preedit (void *ctx, bool clear_only)
{
	if (!g_lx_im.active || !g_lx_im.owner || !g_lx_im.owner->surf)
		return;
	char *pstr = NULL;
	int caret = 0;
	if (!clear_only && ctx && g_lx_im.orig.get_preedit_string)
		g_lx_im.orig.get_preedit_string(ctx, &pstr, NULL, &caret);
	const char *txt = pstr ? pstr : "";
	egfx_kv_t kvs[2];
	memset(kvs, 0, sizeof kvs);
	kvs[0].key = "text";
	kvs[0].value.kind = EGFX_VAL_STRING;
	kvs[0].value.as.str.ptr = txt;
	kvs[0].value.as.str.len = strlen(txt);
	kvs[1].key = "caret";
	kvs[1].value.kind = EGFX_VAL_INT;
	kvs[1].value.as.i = caret >= 0 ? caret : 0;
	egfx_surface_emit_custom(g_lx_im.owner->surf, "ime-preedit", kvs, 2);
	if (pstr && g_lx.XFree) {
		void (*gf)(void *) = (void (*)(void *)) (g_lx.glib ? dlsym(g_lx.glib, "g_free") : NULL);
		if (gf) gf(pstr);
	}
}

static void
lx_im_hook_preedit_changed (void *ctx)
{
	if (g_lx_im.orig.preedit_changed)
		g_lx_im.orig.preedit_changed(ctx);
	if (g_lx_im.active && ctx == g_lx_im.emacs_ctx)
		lx_im_emit_preedit(ctx, false);
}

static void
lx_im_hook_preedit_end (void *ctx)
{
	if (g_lx_im.orig.preedit_end)
		g_lx_im.orig.preedit_end(ctx);
	if (g_lx_im.active && ctx == g_lx_im.emacs_ctx)
		lx_im_emit_preedit(ctx, true);
}

static void
lx_im_hook_focus_out (void *ctx)
{
	if (ctx == g_lx_im.emacs_ctx)
		g_lx_im.has_pushed = false;
	if (g_lx_im.orig.focus_out)
		g_lx_im.orig.focus_out(ctx);
}

static void
lx_im_hook_set_cursor_location (void *ctx, void *area)
{
	if (!g_lx_im.orig.set_cursor_location)
		return;
	if (g_lx_im.active && ctx) {
		egfx_cairo_rect_t r = { 0, 0, 2, 18 };
		if (lx_im_match_emacs_ctx(ctx, NULL, &r)) {
			g_lx_im.has_pushed = true;
			g_lx_im.last_pushed = r;
			g_lx_im.orig.set_cursor_location(ctx, &r);
			return;
		}
	} else if (ctx && !g_lx_im.emacs_ctx) {
		(void) lx_im_match_emacs_ctx(ctx, NULL, NULL);
	}
	g_lx_im.orig.set_cursor_location(ctx, area);
}

static void
lx_im_ensure_hook (void)
{
	if (g_lx_im.attempted)
		return;
	g_lx_im.attempted = true;
	if (g_lx.is_gtk4 || !g_lx.g_object_get_type || !g_lx.g_type_query
	    || !g_lx.g_type_class_ref || !g_lx.gtk_im_context_get_type
	    || !g_lx.gtk_im_multicontext_get_type)
		return;
	size_t obj_t = g_lx.g_object_get_type();
	size_t im_t  = g_lx.gtk_im_context_get_type();
	size_t mc_t  = g_lx.gtk_im_multicontext_get_type();
	if (!obj_t || !im_t || !mc_t)
		return;
	lx_gtype_query_t obj_q = { 0, NULL, 0, 0 };
	lx_gtype_query_t im_q  = { 0, NULL, 0, 0 };
	lx_gtype_query_t mc_q  = { 0, NULL, 0, 0 };
	g_lx.g_type_query(obj_t, &obj_q);
	g_lx.g_type_query(im_t, &im_q);
	g_lx.g_type_query(mc_t, &mc_q);
	if (obj_q.class_size == 0
	    || im_q.class_size != obj_q.class_size + (uint32_t) sizeof(lx_gtk_im_vtable_t)
	    || mc_q.class_size < im_q.class_size)
		return;
	void *mc_klass = g_lx.g_type_class_ref(mc_t);
	if (!mc_klass)
		return;
	lx_gtk_im_vtable_t *vt =
		(lx_gtk_im_vtable_t *) ((char *) mc_klass + obj_q.class_size);
	g_lx_im.orig = *vt;
	if (vt->preedit_changed)     vt->preedit_changed     = lx_im_hook_preedit_changed;
	if (vt->preedit_end)         vt->preedit_end         = lx_im_hook_preedit_end;
	if (vt->set_client_window)   vt->set_client_window   = lx_im_hook_set_client_window;
	if (vt->filter_keypress)     vt->filter_keypress     = lx_im_hook_filter_keypress;
	if (vt->focus_in)            vt->focus_in            = lx_im_hook_focus_in;
	if (vt->focus_out)           vt->focus_out           = lx_im_hook_focus_out;
	if (vt->set_cursor_location) vt->set_cursor_location = lx_im_hook_set_cursor_location;
	g_lx_im.hooked = true;
}

void
egfx_host_set_ime_spot (egfx_host_t *h, bool active,
                        double x, double y, double w, double h_px)
{
	lx_ensure_libs();
	lx_im_ensure_hook();
	if (!active) {
		if (h && g_lx_im.owner == h) {
			g_lx_im.active = false;
			g_lx_im.owner = NULL;
			g_lx_im.owner_gw = NULL;
			g_lx_im.has_pushed = false;
		}
		return;
	}
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	g_lx_im.owner = h;
	g_lx_im.owner_gw = h->top_gtk_win ? h->top_gtk_win : lx_find_gtk_win(NULL, 0, 0);
	g_lx_im.active = true;
	g_lx_im.x = (int) llround(x);
	g_lx_im.y = (int) llround(y);
	g_lx_im.w = (w >= 1.0) ? (int) llround(w) : 2;
	g_lx_im.h = (h_px >= 1.0) ? (int) llround(h_px) : 18;
	if (g_lx_im.emacs_ctx)
		lx_im_push_spot_now(g_lx_im.emacs_ctx, false);
}

void
egfx_host_sync_batch_begin (void)
{
	if (g_lx_sync_batch_depth++ == 0)
		g_lx_pending_hide_count = 0;
}

void
egfx_host_sync_batch_end (void)
{
	if (g_lx_sync_batch_depth <= 0)
		return;
	if (--g_lx_sync_batch_depth > 0)
		return;
	int cnt = g_lx_pending_hide_count;
	g_lx_pending_hide_count = 0;
	for (int i = 0; i < cnt; i++) {
		egfx_host_t *h = g_lx_pending_hides[i];
		g_lx_pending_hides[i] = NULL;
		if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire)
		    || atomic_load_explicit(&h->visible, memory_order_acquire))
			continue;
		void *host_w = lx_gtk_host_widget(h);
		if (host_w && g_lx.gtk_widget_hide)
			g_lx.gtk_widget_hide(host_w);
	}
}
