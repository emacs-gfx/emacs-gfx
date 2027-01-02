/* egfx_host_macos.m --- Native macOS Metal compositor host for egfx  -*- objc -*-

   Embeds a hardware-accelerated CAMetalLayer inside any Emacs NSWindow
   (including posframe child frames) with zero Emacs source patches and zero
   OpenGL / CGL dependencies:
   - Outer ClipView with masksToBounds, cornerRadius, and CAShapeLayer even-odd
     occlusion hole-punching mask
   - Premultiplied transparent alpha compositing (`opaque = NO') and opacity
   - Explicit Z-order sibling sorting across multiple egfx surfaces in a frame
   - Three-level input routing: pass-through, hybrid (mouse/wheel/pinch without
     stealing keyboard focus), and capture (full keyboard key-down/key-up)
   - Modern AppKit cursor tracking (`NSTrackingCursorUpdate` / `cursorUpdate:`)
   - Demand-driven 0%-idle rendering (`on-demand') and paced continuous timer
     (`vsync') that sleeps automatically when hidden
   - Synchronous offscreen RGBA8 readback via native Metal render target

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_internal.h"
#include "egfx_host_fsm.h"
#include "egfx_gamepad.h"
#include "egfx_keymap.h"

/* -------------------------------------------------------------------------
   Process-wide Metal device and AppKit helpers
   ------------------------------------------------------------------------- */

static id<MTLDevice>
egfx_macos_mtl_device (void)
{
	static id<MTLDevice> s_dev = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		s_dev = MTLCreateSystemDefaultDevice();
	});
	return s_dev;
}

static uint32_t
egfx_macos_modifiers (NSEventModifierFlags flags)
{
	uint32_t m = 0;
	if (flags & NSEventModifierFlagShift)   m |= EGFX_MOD_SHIFT;
	if (flags & NSEventModifierFlagControl) m |= EGFX_MOD_CTRL;
	if (flags & NSEventModifierFlagOption)  m |= EGFX_MOD_ALT;
	if (flags & NSEventModifierFlagCommand) m |= EGFX_MOD_SUPER;
	return m;
}

static uint32_t
egfx_macos_phase (NSEventPhase p)
{
	if (p & NSEventPhaseBegan)   return EGFX_PHASE_BEGIN;
	if (p & NSEventPhaseChanged) return EGFX_PHASE_CHANGED;
	if (p & (NSEventPhaseEnded | NSEventPhaseCancelled)) return EGFX_PHASE_END;
	return EGFX_PHASE_NONE;
}

static NSCursor *
egfx_macos_cursor_for_kind (int cursor_kind)
{
	switch (cursor_kind) {
	case 1:  return [NSCursor pointingHandCursor];
	case 2:  return [NSCursor IBeamCursor];
	case 3:  return [NSCursor resizeLeftRightCursor];
	case 4:  return [NSCursor resizeUpDownCursor];
	case 5:  return [NSCursor openHandCursor];
	default: return [NSCursor arrowCursor];
	}
}

static CGColorSpaceRef
egfx_macos_srgb_colorspace (void)
{
	static CGColorSpaceRef s_cs = NULL;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		s_cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	});
	return s_cs;
}

struct egfx_host {
	egfx_surface_t *surf;
	bool native_container;
	CFTypeRef clip_view_ref;
	CFTypeRef host_view_ref;
	CFTypeRef layer_ref;
	CFTypeRef attached_win;
	CFTypeRef display_link_ref;
	dispatch_source_t pace_timer;
	bool timer_running;
	double timer_fps;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int pending_redraw;
	atomic_int busy_retries;
	double last_x, last_y, last_w, last_h, last_scale;
	double last_cx, last_cy, last_cw, last_ch;
	double last_opacity, last_corner;
	float last_bg_rgba[4];
	int last_z;
	bool last_transparent;
	egfx_pointer_mode_t last_pointer_mode;
	egfx_keyboard_mode_t last_keyboard_mode;
	int last_hole_count;
	egfx_rect_t last_holes[EGFX_MAX_HOLES];
	double last_right_hit_inset;
	int cursor_kind;
	bool has_rect;
	bool pointer_locked;
	bool ime_spot_active;
	double ime_spot_x, ime_spot_y, ime_spot_w, ime_spot_h;
	egfx_host_fsm_t fsm;
};

static egfx_host_t *g_macos_locked_host = NULL;

static void
egfx_macos_set_pointer_lock (egfx_host_t *h, bool lock)
{
	if (!h)
		return;
	if (lock) {
		if (g_macos_locked_host && g_macos_locked_host != h)
			egfx_macos_set_pointer_lock(g_macos_locked_host, false);
		if (h->pointer_locked)
			return;
		NSView *view = (__bridge NSView *) h->host_view_ref;
		if (view && view.window) {
			NSRect vr = [view convertRect:view.bounds toView:nil];
			NSRect sr = [view.window convertRectToScreen:vr];
			NSScreen *primary = [[NSScreen screens] firstObject];
			CGFloat ph = primary ? primary.frame.size.height : 0.0;
			if (ph > 0.0) {
				CGPoint center = CGPointMake(
					sr.origin.x + sr.size.width * 0.5,
					ph - (sr.origin.y + sr.size.height * 0.5));
				CGWarpMouseCursorPosition(center);
			}
		}
		CGAssociateMouseAndMouseCursorPosition(false);
		[NSCursor hide];
		h->pointer_locked = true;
		g_macos_locked_host = h;
	} else {
		if (!h->pointer_locked)
			return;
		h->pointer_locked = false;
		if (g_macos_locked_host == h)
			g_macos_locked_host = NULL;
		CGAssociateMouseAndMouseCursorPosition(true);
		[NSCursor unhide];
	}
}

static bool
egfx_macos_point_in_hole (const egfx_host_t *h, NSView *clip_view, NSPoint pt_in_clip)
{
	if (!h || !clip_view)
		return false;
	if (h->last_right_hit_inset > 0.0
	    && pt_in_clip.x >= clip_view.bounds.size.width - h->last_right_hit_inset)
		return true;
	if (h->last_hole_count <= 0)
		return false;
	double ly = clip_view.bounds.size.height - pt_in_clip.y;
	for (int i = 0; i < h->last_hole_count; i++) {
		egfx_rect_t r = h->last_holes[i];
		if (pt_in_clip.x >= r.x && pt_in_clip.x <= r.x + r.w &&
		    ly >= r.y && ly <= r.y + r.h)
			return true;
	}
	return false;
}

static void egfx_macos_present_visible (egfx_host_t *h);

static NSView *
egfx_macos_find_focusable_subview (NSView *root)
{
	if (!root)
		return nil;
	for (NSView *sub in root.subviews) {
		if (sub.isHidden)
			continue;
		if (sub.acceptsFirstResponder)
			return sub;
		NSView *found = egfx_macos_find_focusable_subview(sub);
		if (found)
			return found;
	}
	return nil;
}

static void
egfx_macos_restore_emacs_focus (NSView *view)
{
	if (!view || !view.window)
		return;
	NSWindow *win = view.window;
	NSResponder *fr = win.firstResponder;
	if (!fr)
		return;
	if (fr != view && !([fr isKindOfClass:[NSView class]]
	                    && [(NSView *) fr isDescendantOf:view]))
		return;
	NSResponder *target = win.contentView;
	id del = win.delegate;
	if ([del isKindOfClass:[NSView class]]
	    && [(NSView *) del isDescendantOf:win.contentView])
		target = (NSResponder *) del;
	[win makeFirstResponder:target];
}

/* -------------------------------------------------------------------------
   Clipping container NSView (handles partial scrolling, corner radius, holes)
   ------------------------------------------------------------------------- */

@interface NSObject (EgfxNativeHoverSuspension)
- (void)egfxSetHoverSuspended:(BOOL)suspended;
@end

@interface EgfxClipView : NSView
@property (nonatomic, assign) egfx_host_t *host;
@property (nonatomic, assign) NSInteger zOrder;
@property (nonatomic, assign) BOOL trackingSuspended;
@end

static void egfx_macos_apply_subtree_hover_suspended (NSView *root, BOOL suspend);

static BOOL
egfx_macos_host_is_opaque (const egfx_host_t *h)
{
	return h
		&& !atomic_load_explicit(&h->destroyed, memory_order_acquire)
		&& atomic_load_explicit(&h->visible, memory_order_acquire)
		&& !h->last_transparent
		&& h->last_opacity >= 0.999
		&& h->last_corner <= 0.25
		&& h->last_hole_count <= 0;
}

@implementation EgfxClipView

- (BOOL)isOpaque
{
	return egfx_macos_host_is_opaque(_host);
}

- (NSView *)hitTest:(NSPoint)point
{
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return nil;
	if (!atomic_load_explicit(&h->visible, memory_order_acquire))
		return nil;
	if (!h->native_container
	    && h->last_pointer_mode != EGFX_POINTER_CAPTURE
	    && h->last_pointer_mode != EGFX_POINTER_LOCK)
		return nil;
	/* Pass pointer hits through occlusion holes & window-divider edge to Emacs. */
	NSPoint local = [self convertPoint:point fromView:self.superview];
	if (!NSPointInRect(local, self.bounds))
		return nil;
	if (egfx_macos_point_in_hole(h, self, local))
		return nil;
	return [super hitTest:point];
}

- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (BOOL)acceptsFirstMouse:(NSEvent *)ev
{
	(void) ev;
	egfx_host_t *h = _host;
	return h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
		&& (h->native_container
		    || h->last_pointer_mode == EGFX_POINTER_CAPTURE
		    || h->last_pointer_mode == EGFX_POINTER_LOCK
		    || h->last_keyboard_mode == EGFX_KEYBOARD_RAW
		    || h->last_keyboard_mode == EGFX_KEYBOARD_IME);
}

- (void)didAddSubview:(NSView *)subview
{
	[super didAddSubview:subview];
	if (_trackingSuspended && subview)
		egfx_macos_apply_subtree_hover_suspended(subview, YES);
}

@end

/* -------------------------------------------------------------------------
   GNU Emacs AppKit interoperability hooks (installed once per process)

   1. EmacsApp -sendEvent: drops every NSEventTypeMouseMoved whenever no
      EmacsWindow holds focus (nsterm.m).  Forward MouseMoved events targeting
      non-Emacs windows (e.g. detached Web Inspector or Document PiP panels)
      directly to NSApplication -sendEvent: so hover and resize cursors work.
   2. EmacsView covers the full contentView behind EgfxClipView and registers a
      window-wide cursor rect plus firstResponder mouseMoved: cursor resets.
      Exclude visible interactive EgfxClipView regions (preserving occlusion
      holes) from EmacsView -addCursorRect:cursor: and suppress pure
      NSEventTypeMouseMoved (never drags) over them so embedded WebViews and
      canvases keep browser-native cursors and resizer feedback.
   ------------------------------------------------------------------------- */

static Class s_egfx_emacs_win_cls = Nil;
static Class s_egfx_emacs_view_cls = Nil;
static void (*s_egfx_orig_app_send_event)(id, SEL, NSEvent *) = NULL;
static void (*s_egfx_super_app_send_event)(id, SEL, NSEvent *) = NULL;
static void (*s_egfx_orig_view_mouse_moved)(id, SEL, NSEvent *) = NULL;
static void (*s_egfx_orig_view_mouse_exited)(id, SEL, NSEvent *) = NULL;
static void (*s_egfx_orig_view_add_cursor_rect)(id, SEL, NSRect, NSCursor *) = NULL;
static NSRect (*s_egfx_orig_view_first_rect)(id, SEL, NSRange, NSRangePointer) = NULL;
static void (*s_egfx_orig_view_set_marked_text)(id, SEL, id, NSRange, NSRange) = NULL;
static void (*s_egfx_orig_view_unmark_text)(id, SEL) = NULL;
static void (*s_egfx_orig_view_insert_text)(id, SEL, id, NSRange) = NULL;
static void (*s_egfx_orig_view_key_down)(id, SEL, NSEvent *) = NULL;
static Ivar s_egfx_ivar_processing_compose = NULL;
static BOOL s_egfx_pointer_over_clip = NO;

static void egfx_macos_emit_utf8_chunks (egfx_surface_t *surf, egfx_event_type_t type,
                                         const char *utf8, uint32_t code_first,
                                         uint32_t code_cont, bool bracket_paste,
                                         uint32_t clicks_val);

static uint32_t
egfx_macos_utf16_to_codepoints (NSString *s, NSUInteger u16_idx)
{
	if (!s || s.length == 0 || u16_idx == 0)
		return 0;
	NSUInteger lim = MIN(u16_idx, s.length);
	uint32_t count = 0;
	for (NSUInteger i = 0; i < lim; i++) {
		unichar c = [s characterAtIndex:i];
		if (c >= 0xD800 && c <= 0xDBFF && i + 1 < lim) {
			unichar lo = [s characterAtIndex:i + 1];
			if (lo >= 0xDC00 && lo <= 0xDFFF)
				i++;
		}
		count++;
	}
	return count;
}

static NSView *
egfx_macos_find_emacs_view (NSWindow *win)
{
	if (!win || !win.contentView || !s_egfx_emacs_view_cls)
		return nil;
	for (NSView *sv in win.contentView.subviews) {
		if ([sv isKindOfClass:s_egfx_emacs_view_cls])
			return sv;
	}
	return nil;
}

static BOOL
egfx_macos_clip_is_active_overlay (EgfxClipView *clip)
{
	egfx_host_t *h = clip ? clip.host : NULL;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return NO;
	if (!atomic_load_explicit(&h->visible, memory_order_acquire) || clip.isHidden)
		return NO;
	return h->native_container
		|| h->last_pointer_mode == EGFX_POINTER_CAPTURE
		|| h->last_pointer_mode == EGFX_POINTER_LOCK;
}

static NSRect
egfx_macos_clip_hit_rect_in_cv (EgfxClipView *clip, NSView *cv)
{
	if (!clip || !cv)
		return NSZeroRect;
	NSRect b = clip.bounds;
	if (clip.host && clip.host->last_right_hit_inset > 0.0)
		b.size.width = fmax(0.0, b.size.width - (CGFloat) clip.host->last_right_hit_inset);
	if (b.size.width < 0.5 || b.size.height < 0.5)
		return NSZeroRect;
	return [cv convertRect:b fromView:clip];
}

static EgfxClipView *
egfx_macos_top_active_clip (NSWindow *win, NSPoint loc_in_win)
{
	NSView *cv = win ? win.contentView : nil;
	if (!cv)
		return nil;
	NSPoint pt_in_cv = [cv convertPoint:loc_in_win fromView:nil];
	NSArray<NSView *> *subs = cv.subviews;
	for (NSInteger i = (NSInteger) subs.count - 1; i >= 0; i--) {
		NSView *sv = subs[(NSUInteger) i];
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *clip = (EgfxClipView *) sv;
		if (!egfx_macos_clip_is_active_overlay(clip))
			continue;
		NSPoint local = [clip convertPoint:pt_in_cv fromView:cv];
		if (NSPointInRect(local, clip.bounds)
		    && !egfx_macos_point_in_hole(clip.host, clip, local))
			return clip;
	}
	return nil;
}

static BOOL
egfx_macos_point_over_active_clip (NSView *emacs_view, NSPoint loc_in_win)
{
	NSWindow *win = emacs_view ? emacs_view.window : nil;
	return egfx_macos_top_active_clip(win, loc_in_win) != nil;
}

/* Dismiss any active or pending native AppKit tooltip timer/panel without
   mutating `_toolTipsByView' or any view's live `trackingAreas'.
   INVARIANT: L0 container hosts must NEVER detach and re-add foreign child
   views' `trackingAreas' — AppKit `NSToolTipManager' stores unretained
   `NSToolTip *' pointers (`options & 0x1000') inside its private
   `NSTrackingArea's, and `WKWebView' tracks a single `m_primaryTrackingArea'.
   Only purge `NSToolTipManager'-owned `NSTrackingArea's when `NSToolTipManager'
   itself reports `-[NSToolTipManager viewHasToolTips:] == NO'. */
static id
egfx_macos_shared_tooltip_manager (void)
{
	Class mgr_cls = NSClassFromString(@"NSToolTipManager");
	SEL shared_sel = NSSelectorFromString(@"sharedToolTipManager");
	if (!mgr_cls || ![mgr_cls respondsToSelector:shared_sel])
		return nil;
	return ((id (*)(id, SEL)) objc_msgSend)(mgr_cls, shared_sel);
}

static void
egfx_macos_abort_native_tooltips (void)
{
	id mgr = egfx_macos_shared_tooltip_manager();
	SEL abort_sel = NSSelectorFromString(@"abortToolTip");
	if (mgr && [mgr respondsToSelector:abort_sel])
		((void (*)(id, SEL)) objc_msgSend)(mgr, abort_sel);
}

static void
egfx_macos_purge_orphaned_tooltip_areas (NSView *view)
{
	if (!view || view.trackingAreas.count == 0)
		return;
	id mgr = egfx_macos_shared_tooltip_manager();
	SEL has_sel = NSSelectorFromString(@"viewHasToolTips:");
	if (!mgr || ![mgr respondsToSelector:has_sel])
		return;
	BOOL has_tips = ((BOOL (*)(id, SEL, NSView *)) objc_msgSend)(
		mgr, has_sel, view);
	if (has_tips)
		return;
	for (NSTrackingArea *ta in [view.trackingAreas copy]) {
		if (ta.owner == mgr)
			[view removeTrackingArea:ta];
	}
}

static void
egfx_macos_clear_subtree_tooltips (NSView *root)
{
	if (!root)
		return;
	[root removeAllToolTips];
	egfx_macos_purge_orphaned_tooltip_areas(root);
	for (NSView *sv in [root.subviews copy])
		egfx_macos_clear_subtree_tooltips(sv);
}

static void
egfx_macos_apply_subtree_hover_suspended (NSView *root, BOOL suspend)
{
	if (!root)
		return;
	if ([root respondsToSelector:@selector(egfxSetHoverSuspended:)]) {
		[(id) root egfxSetHoverSuspended:suspend];
	} else {
		SEL ign_sel = NSSelectorFromString(@"_setIgnoresMouseMoveEvents:");
		if ([root respondsToSelector:ign_sel])
			((void (*)(id, SEL, BOOL)) objc_msgSend)(root, ign_sel, suspend);
	}
	if (suspend)
		egfx_macos_purge_orphaned_tooltip_areas(root);
	for (NSView *sv in [root.subviews copy])
		egfx_macos_apply_subtree_hover_suspended(sv, suspend);
}

static void
egfx_macos_set_clip_tracking_suspended (EgfxClipView *clip, BOOL suspend)
{
	if (!clip || !clip.host || !clip.host->native_container)
		return;
	BOOL want = suspend ? YES : NO;
	if (clip.trackingSuspended == want)
		return;
	clip.trackingSuspended = want;
	if (want)
		egfx_macos_abort_native_tooltips();
	egfx_macos_apply_subtree_hover_suspended(clip, want);
}

static BOOL
egfx_macos_clip_fully_occluded_in_cv (NSView *cv, NSUInteger idx, EgfxClipView *clip)
{
	if (!clip || !cv || !egfx_macos_clip_is_active_overlay(clip))
		return YES;
	NSRect r = egfx_macos_clip_hit_rect_in_cv(clip, cv);
	if (NSIsEmptyRect(r))
		return YES;
	NSArray<NSView *> *subs = cv.subviews;
	NSUInteger count = subs.count;
	for (NSUInteger j = idx + 1; j < count; j++) {
		NSView *sv = subs[j];
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *above = (EgfxClipView *) sv;
		if (!egfx_macos_clip_is_active_overlay(above))
			continue;
		if (above.host && above.host->last_hole_count > 0)
			continue;
		NSRect ar = egfx_macos_clip_hit_rect_in_cv(above, cv);
		if (NSIsEmptyRect(ar))
			continue;
		NSRect padded = NSInsetRect(ar, -0.5, -0.5);
		if (NSContainsRect(padded, r))
			return YES;
	}
	return NO;
}

static void
egfx_macos_reconcile_window_tracking (NSWindow *win)
{
	NSView *cv = win ? win.contentView : nil;
	if (!cv)
		return;
	NSPoint loc = [win mouseLocationOutsideOfEventStream];
	NSPoint pt_in_cv = [cv convertPoint:loc fromView:nil];
	EgfxClipView *top_clip = egfx_macos_top_active_clip(win, loc);
	NSArray<NSView *> *subs = cv.subviews;
	NSUInteger count = subs.count;
	for (NSUInteger i = 0; i < count; i++) {
		NSView *sv = subs[i];
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *clip = (EgfxClipView *) sv;
		if (!clip.host || !clip.host->native_container)
			continue;
		if (!egfx_macos_clip_is_active_overlay(clip)) {
			if (!clip.trackingSuspended)
				egfx_macos_set_clip_tracking_suspended(clip, YES);
			continue;
		}
		BOOL occluded = egfx_macos_clip_fully_occluded_in_cv(cv, i, clip);
		if (!occluded && clip != top_clip) {
			NSPoint local = [clip convertPoint:pt_in_cv fromView:cv];
			if (NSPointInRect(local, clip.bounds))
				occluded = YES;
		}
		egfx_macos_set_clip_tracking_suspended(clip, occluded);
	}
}

static void
egfx_macos_reconcile_pointer_tracking (NSWindow *win, NSEvent *ev)
{
	NSView *cv = (win && ev) ? win.contentView : nil;
	if (!cv)
		return;
	NSPoint loc = ev.locationInWindow;
	NSPoint pt_in_cv = [cv convertPoint:loc fromView:nil];
	EgfxClipView *top_clip = egfx_macos_top_active_clip(win, loc);
	NSArray<NSView *> *subs = cv.subviews;
	NSUInteger count = subs.count;
	for (NSUInteger i = 0; i < count; i++) {
		NSView *sv = subs[i];
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *clip = (EgfxClipView *) sv;
		if (!clip.host || !clip.host->native_container)
			continue;
		if (!egfx_macos_clip_is_active_overlay(clip)) {
			if (!clip.trackingSuspended)
				egfx_macos_set_clip_tracking_suspended(clip, YES);
			continue;
		}
		if (clip == top_clip) {
			if (clip.trackingSuspended)
				egfx_macos_set_clip_tracking_suspended(clip, NO);
		} else if (!clip.trackingSuspended) {
			NSPoint local = [clip convertPoint:pt_in_cv fromView:cv];
			if (NSPointInRect(local, clip.bounds)
			    || egfx_macos_clip_fully_occluded_in_cv(cv, i, clip))
				egfx_macos_set_clip_tracking_suspended(clip, YES);
		}
	}
}

static int
egfx_macos_subtract_rect (NSRect *rects, int count, int cap, NSRect cut)
{
	NSRect out[64];
	if (cap > 64)
		cap = 64;
	int nout = 0;
	for (int i = 0; i < count; i++) {
		NSRect r = rects[i];
		NSRect inter = NSIntersectionRect(r, cut);
		if (inter.size.width < 0.5 || inter.size.height < 0.5) {
			if (nout < cap)
				out[nout++] = r;
			continue;
		}
		CGFloat lw = inter.origin.x - r.origin.x;
		if (lw >= 0.5 && nout < cap)
			out[nout++] = NSMakeRect(r.origin.x, r.origin.y, lw, r.size.height);
		CGFloat rx = NSMaxX(inter);
		CGFloat rw = NSMaxX(r) - rx;
		if (rw >= 0.5 && nout < cap)
			out[nout++] = NSMakeRect(rx, r.origin.y, rw, r.size.height);
		CGFloat bh = inter.origin.y - r.origin.y;
		if (bh >= 0.5 && nout < cap)
			out[nout++] = NSMakeRect(inter.origin.x, r.origin.y, inter.size.width, bh);
		CGFloat ty = NSMaxY(inter);
		CGFloat th = NSMaxY(r) - ty;
		if (th >= 0.5 && nout < cap)
			out[nout++] = NSMakeRect(inter.origin.x, ty, inter.size.width, th);
	}
	memcpy(rects, out, (size_t) nout * sizeof(NSRect));
	return nout;
}

static void
egfx_emacs_app_send_event (id self, SEL _cmd, NSEvent *ev)
{
	if (ev) {
		NSEventType et = ev.type;
		BOOL is_click = (et == NSEventTypeLeftMouseDown
		                 || et == NSEventTypeRightMouseDown
		                 || et == NSEventTypeOtherMouseDown);
		BOOL is_ptr = (is_click
		               || et == NSEventTypeMouseMoved
		               || et == NSEventTypeScrollWheel);
		NSWindow *win = ev.window;
		if (is_ptr && win) {
			if (s_egfx_emacs_win_cls && [win isKindOfClass:s_egfx_emacs_win_cls]) {
				egfx_macos_reconcile_pointer_tracking(win, ev);
				NSView *eview = egfx_macos_find_emacs_view(win);
				BOOL over_clip = eview
					&& egfx_macos_point_over_active_clip(eview, ev.locationInWindow);
				if (over_clip) {
					if (!s_egfx_pointer_over_clip) {
						s_egfx_pointer_over_clip = YES;
						/* Clear any lingering header-line/mode-line mouse-face
						   on EmacsView without altering NSCursor, and wake Elisp
						   to cancel any active or delayed Emacs tooltip. */
						if (s_egfx_orig_view_mouse_exited)
							s_egfx_orig_view_mouse_exited(
								eview, @selector(mouseExited:), ev);
						egfx_request_tooltip_dismiss();
					} else if (is_click) {
						egfx_request_tooltip_dismiss();
					}
				} else {
					s_egfx_pointer_over_clip = NO;
				}
			} else {
				if (!s_egfx_pointer_over_clip || is_click) {
					s_egfx_pointer_over_clip = YES;
					egfx_request_tooltip_dismiss();
				}
			}
		}
		if (et == NSEventTypeFlagsChanged && win
		    && s_egfx_emacs_win_cls && [win isKindOfClass:s_egfx_emacs_win_cls]) {
			NSPoint loc = [win mouseLocationOutsideOfEventStream];
			EgfxClipView *top_clip = egfx_macos_top_active_clip(win, loc);
			egfx_host_t *mh = top_clip ? top_clip.host : NULL;
			if (mh && mh->surf
			    && !atomic_load_explicit(&mh->destroyed, memory_order_acquire)
			    && mh->last_keyboard_mode != EGFX_KEYBOARD_RAW) {
				uint32_t mkey = egfx_key_from_macos(ev.keyCode);
				NSEventModifierFlags mflags = ev.modifierFlags;
				bool has_mod = true;
				bool mdown = false;
				if (mkey == EGFX_KEY_LSHIFT || mkey == EGFX_KEY_RSHIFT)
					mdown = (mflags & NSEventModifierFlagShift) != 0;
				else if (mkey == EGFX_KEY_LCTRL || mkey == EGFX_KEY_RCTRL)
					mdown = (mflags & NSEventModifierFlagControl) != 0;
				else if (mkey == EGFX_KEY_LALT || mkey == EGFX_KEY_RALT)
					mdown = (mflags & NSEventModifierFlagOption) != 0;
				else if (mkey == EGFX_KEY_LSUPER || mkey == EGFX_KEY_RSUPER)
					mdown = (mflags & NSEventModifierFlagCommand) != 0;
				else
					has_mod = false;
				if (has_mod) {
					egfx_input_event_t mie;
					memset(&mie, 0, sizeof mie);
					mie.type = mdown ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
					mie.code = mkey;
					mie.modifiers = egfx_macos_modifiers(mflags);
					egfx_surface_push_event(mh->surf, &mie);
				}
			}
		}
		if (et == NSEventTypeMouseMoved && s_egfx_super_app_send_event
		    && win && (!s_egfx_emacs_win_cls || ![win isKindOfClass:s_egfx_emacs_win_cls])) {
			s_egfx_super_app_send_event(self, _cmd, ev);
			return;
		}
	}
	if (s_egfx_orig_app_send_event)
		s_egfx_orig_app_send_event(self, _cmd, ev);
}

static void
egfx_emacs_view_mouse_exited (id self, SEL _cmd, NSEvent *ev)
{
	if (s_egfx_orig_view_mouse_exited)
		s_egfx_orig_view_mouse_exited(self, _cmd, ev);
	egfx_request_tooltip_dismiss();
}

static void
egfx_emacs_view_mouse_moved (id self, SEL _cmd, NSEvent *ev)
{
	/* Only suppress hover moves; keep LeftMouseDragged / RightMouseDragged /
	   OtherMouseDragged intact so Emacs window divider drags still work. */
	if (ev && ev.type == NSEventTypeMouseMoved
	    && [self isKindOfClass:[NSView class]]
	    && egfx_macos_point_over_active_clip((NSView *) self, ev.locationInWindow))
		return;
	if (s_egfx_orig_view_mouse_moved)
		s_egfx_orig_view_mouse_moved(self, _cmd, ev);
}

static void
egfx_emacs_view_add_cursor_rect (id self, SEL _cmd, NSRect rect, NSCursor *cursor)
{
	if (!s_egfx_orig_view_add_cursor_rect)
		return;
	NSView *view = [self isKindOfClass:[NSView class]] ? (NSView *) self : nil;
	NSView *cv = view ? view.superview : nil;
	if (!view || !cv || rect.size.width < 0.5 || rect.size.height < 0.5) {
		s_egfx_orig_view_add_cursor_rect(self, _cmd, rect, cursor);
		return;
	}
	BOOL has_active = NO;
	for (NSView *sv in cv.subviews) {
		if ([sv isKindOfClass:[EgfxClipView class]]
		    && egfx_macos_clip_is_active_overlay((EgfxClipView *) sv)) {
			has_active = YES;
			break;
		}
	}
	if (!has_active) {
		s_egfx_orig_view_add_cursor_rect(self, _cmd, rect, cursor);
		return;
	}

	NSRect pieces[64];
	int count = 1;
	pieces[0] = rect;
	for (NSView *sv in cv.subviews) {
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *clip = (EgfxClipView *) sv;
		if (!egfx_macos_clip_is_active_overlay(clip))
			continue;
		NSRect cut_bounds = clip.bounds;
		if (clip.host && clip.host->last_right_hit_inset > 0.0)
			cut_bounds.size.width = fmax(
				0.0, cut_bounds.size.width - (CGFloat) clip.host->last_right_hit_inset);
		NSRect cut = [view convertRect:cut_bounds fromView:clip];
		count = egfx_macos_subtract_rect(pieces, count, 64, cut);
		egfx_host_t *h = clip.host;
		if (h && h->last_hole_count > 0) {
			CGFloat ch = clip.bounds.size.height;
			for (int i = 0; i < h->last_hole_count && count < 64; i++) {
				egfx_rect_t hr = h->last_holes[i];
				NSRect h_clip = NSMakeRect(
					(CGFloat) hr.x, ch - (CGFloat) hr.y - (CGFloat) hr.h,
					(CGFloat) hr.w, (CGFloat) hr.h);
				NSRect h_view = NSIntersectionRect(
					rect, [view convertRect:h_clip fromView:clip]);
				if (h_view.size.width >= 0.5 && h_view.size.height >= 0.5)
					pieces[count++] = h_view;
			}
		}
	}
	for (int i = 0; i < count; i++)
		s_egfx_orig_view_add_cursor_rect(self, _cmd, pieces[i], cursor);
}

static egfx_host_t *
egfx_macos_active_ime_spot_host (NSWindow *win)
{
	NSView *cv = win ? win.contentView : nil;
	if (!cv)
		return NULL;
	for (NSView *sv in cv.subviews) {
		if (![sv isKindOfClass:[EgfxClipView class]])
			continue;
		EgfxClipView *clip = (EgfxClipView *) sv;
		egfx_host_t *h = clip.host;
		if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
			continue;
		if (!atomic_load_explicit(&h->visible, memory_order_acquire) || clip.isHidden)
			continue;
		if (h->ime_spot_active)
			return h;
	}
	return NULL;
}

static NSRect
egfx_macos_ime_spot_screen_rect (NSWindow *win, const egfx_host_t *h)
{
	NSView *cv = win ? win.contentView : nil;
	if (!win || !cv || !h)
		return NSZeroRect;
	double cw = fmax(h->ime_spot_w, 2.0);
	double ch = fmax(h->ime_spot_h, 14.0);
	CGFloat cv_h = cv.bounds.size.height;
	CGFloat ay = [cv isFlipped]
		? (CGFloat) h->ime_spot_y
		: (CGFloat) fmax(0.0, (double) cv_h - h->ime_spot_y - ch);
	NSRect cvRect = NSMakeRect((CGFloat) h->ime_spot_x, ay,
	                           (CGFloat) cw, (CGFloat) ch);
	NSRect winRect = [cv convertRect:cvRect toView:nil];
	return [win convertRectToScreen:winRect];
}

static void
egfx_macos_clear_emacs_compose_flag (id view)
{
	if (!view || !s_egfx_ivar_processing_compose)
		return;
	ptrdiff_t off = ivar_getOffset(s_egfx_ivar_processing_compose);
	*((unsigned char *) ((char *) (__bridge void *) view + off)) = 0;
}

static void
egfx_macos_sync_emacs_compose_flag (id view)
{
	if (!view || !s_egfx_ivar_processing_compose)
		return;
	BOOL marked = NO;
	if ([view conformsToProtocol:@protocol(NSTextInputClient)])
		marked = [(id<NSTextInputClient>) view hasMarkedText];
	else if ([view respondsToSelector:@selector(hasMarkedText)])
		marked = [(id) view hasMarkedText];
	if (!marked)
		egfx_macos_clear_emacs_compose_flag(view);
}

static void
egfx_emacs_view_set_marked_text (id self, SEL _cmd, id string,
                                 NSRange selectedRange, NSRange replacementRange)
{
	NSView *view = [self isKindOfClass:[NSView class]] ? (NSView *) self : nil;
	egfx_host_t *h = view ? egfx_macos_active_ime_spot_host(view.window) : NULL;
	if (h && h->surf) {
		NSString *plain = [string isKindOfClass:[NSAttributedString class]]
			? [(NSAttributedString *) string string]
			: ([string isKindOfClass:[NSString class]] ? (NSString *) string : @"");
		const char *utf8 = plain ? [plain UTF8String] : NULL;
		if (!utf8 || !utf8[0]) {
			egfx_input_event_t ie;
			memset(&ie, 0, sizeof ie);
			ie.type = EGFX_EV_IME_PREEDIT;
			ie.code = 0;
			egfx_surface_push_event(h->surf, &ie);
		} else {
			uint32_t cur_chars = egfx_macos_utf16_to_codepoints(plain, selectedRange.location);
			egfx_macos_emit_utf8_chunks(h->surf, EGFX_EV_IME_PREEDIT,
			                            utf8, 1u, 2u, false, cur_chars);
		}
	}
	if (s_egfx_orig_view_set_marked_text)
		s_egfx_orig_view_set_marked_text(self, _cmd, string, selectedRange, replacementRange);
	egfx_macos_sync_emacs_compose_flag(self);
}

static void
egfx_emacs_view_unmark_text (id self, SEL _cmd)
{
	NSView *view = [self isKindOfClass:[NSView class]] ? (NSView *) self : nil;
	egfx_host_t *h = view ? egfx_macos_active_ime_spot_host(view.window) : NULL;
	if (h && h->surf) {
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_IME_PREEDIT;
		ie.code = 0;
		egfx_surface_push_event(h->surf, &ie);
	}
	if (s_egfx_orig_view_unmark_text)
		s_egfx_orig_view_unmark_text(self, _cmd);
	egfx_macos_clear_emacs_compose_flag(self);
}

static void
egfx_emacs_view_insert_text (id self, SEL _cmd, id string, NSRange replacementRange)
{
	NSView *view = [self isKindOfClass:[NSView class]] ? (NSView *) self : nil;
	egfx_host_t *h = view ? egfx_macos_active_ime_spot_host(view.window) : NULL;
	if (h && h->surf) {
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_IME_PREEDIT;
		ie.code = 0;
		egfx_surface_push_event(h->surf, &ie);
	}
	if (s_egfx_orig_view_insert_text)
		s_egfx_orig_view_insert_text(self, _cmd, string, replacementRange);
	egfx_macos_sync_emacs_compose_flag(self);
}

static void
egfx_emacs_view_key_down (id self, SEL _cmd, NSEvent *ev)
{
	/* GNU Emacs nsterm.m sets `processingCompose = YES` unconditionally before
	   `[self interpretKeyEvents:]` and skips all Ctrl/Meta/Command key handling
	   while `processingCompose` is non-zero.  When a macOS IME (e.g. DoubaoIme
	   SuperAssociation or Squirrel) consumes a key without `insertText:` or keeps
	   a post-commit association marked range open, the very next `C-c` / `C-x` /
	   `M-x` would otherwise be swallowed into `interpretKeyEvents:`. */
	if (ev && ev.type == NSEventTypeKeyDown) {
		NSEventModifierFlags mods =
			ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
		BOOL has_cmd = (mods & NSEventModifierFlagCommand) != 0;
		BOOL has_ctrl = (mods & NSEventModifierFlagControl) != 0;
		BOOL has_opt = (mods & NSEventModifierFlagOption) != 0;
		BOOL has_shift = (mods & NSEventModifierFlagShift) != 0;
		NSString *ch = [ev.charactersIgnoringModifiers lowercaseString];
		BOOL emacs_prefix_chord =
			(!has_cmd && has_ctrl && !has_opt && !has_shift
			 && ([ch isEqualToString:@"c"] || [ch isEqualToString:@"x"]))
			|| (!has_cmd && !has_ctrl && has_opt && !has_shift
			    && [ch isEqualToString:@"x"])
			|| (has_cmd && !has_ctrl && !has_opt);
		if (emacs_prefix_chord) {
			BOOL marked = ([self conformsToProtocol:@protocol(NSTextInputClient)]
			               && [(id<NSTextInputClient>) self hasMarkedText]);
			if (marked) {
				if ([self isKindOfClass:[NSView class]]
				    && [(NSView *) self inputContext])
					[[(NSView *) self inputContext] discardMarkedText];
				if ([self respondsToSelector:@selector(unmarkText)])
					[(id<NSTextInputClient>) self unmarkText];
			}
			egfx_macos_clear_emacs_compose_flag(self);
		} else {
			egfx_macos_sync_emacs_compose_flag(self);
		}
	}
	if (s_egfx_orig_view_key_down)
		s_egfx_orig_view_key_down(self, _cmd, ev);
	egfx_macos_sync_emacs_compose_flag(self);
}

static NSRect
egfx_emacs_view_first_rect_for_char_range (id self, SEL _cmd,
                                           NSRange range, NSRangePointer actualRange)
{
	NSView *view = [self isKindOfClass:[NSView class]] ? (NSView *) self : nil;
	NSView *cv = view ? view.superview : nil;
	NSWindow *win = view ? view.window : nil;
	if (cv && win) {
		egfx_host_t *spot_h = egfx_macos_active_ime_spot_host(win);
		if (spot_h) {
			if (actualRange)
				*actualRange = range;
			return egfx_macos_ime_spot_screen_rect(win, spot_h);
		}
		for (NSView *sv in cv.subviews) {
			if (![sv isKindOfClass:[EgfxClipView class]])
				continue;
			EgfxClipView *clip = (EgfxClipView *) sv;
			egfx_host_t *h = clip.host;
			if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
				continue;
			if (!atomic_load_explicit(&h->visible, memory_order_acquire) || clip.isHidden)
				continue;
			if (!h->surf->vtable || !h->surf->vtable->call || !h->surf->provider_user)
				continue;
			egfx_val_t val;
			memset(&val, 0, sizeof val);
			char err[64] = {0};
			BOOL matched = NO;
			NSRect screenRect = NSZeroRect;
			if (h->surf->vtable->call(h->surf->provider_user, "ime-cursor-rect",
			                          NULL, 0, &val, err, sizeof err)
			    && val.kind == EGFX_VAL_FLOAT_ARRAY
			    && val.as.f32.ptr && val.as.f32.len >= 5
			    && val.as.f32.ptr[4] > 0.5f) {
				NSView *hview = (__bridge NSView *) h->host_view_ref;
				if (hview && hview.window == win) {
					double cx = val.as.f32.ptr[0];
					double cy = val.as.f32.ptr[1];
					double cw = val.as.f32.ptr[2];
					double ch = val.as.f32.ptr[3];
					double bh = hview.bounds.size.height;
					NSRect local = NSMakeRect(cx, fmax(0.0, bh - cy - ch),
					                          fmax(cw, 2.0), fmax(ch, 14.0));
					NSRect winRect = [hview convertRect:local toView:nil];
					screenRect = [win convertRectToScreen:winRect];
					matched = YES;
				}
			}
			egfx_val_free(&val);
			if (matched) {
				if (actualRange)
					*actualRange = range;
				return screenRect;
			}
		}
	}
	if (s_egfx_orig_view_first_rect)
		return s_egfx_orig_view_first_rect(self, _cmd, range, actualRange);
	return NSZeroRect;
}

static void
egfx_macos_invalidate_emacs_cursor_rects (NSWindow *win)
{
	if (!win || !win.contentView)
		return;
	egfx_macos_reconcile_window_tracking(win);
	if (!s_egfx_emacs_view_cls)
		return;
	for (NSView *sv in win.contentView.subviews) {
		if ([sv isKindOfClass:s_egfx_emacs_view_cls])
			[win invalidateCursorRectsForView:sv];
	}
}

static void
egfx_macos_install_emacs_hooks (void)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		s_egfx_emacs_win_cls = NSClassFromString(@"EmacsWindow");
		s_egfx_emacs_view_cls = NSClassFromString(@"EmacsView");

		Class app_cls = NSClassFromString(@"EmacsApp");
		if (app_cls && app_cls != [NSApplication class]) {
			Method m_app = class_getInstanceMethod(app_cls, @selector(sendEvent:));
			Method m_sup = class_getInstanceMethod(
				class_getSuperclass(app_cls), @selector(sendEvent:));
			if (m_app && m_sup && m_app != m_sup) {
				s_egfx_super_app_send_event =
					(void (*)(id, SEL, NSEvent *)) method_getImplementation(m_sup);
				s_egfx_orig_app_send_event = (void (*)(id, SEL, NSEvent *))
					method_setImplementation(m_app, (IMP) egfx_emacs_app_send_event);
			}
		}

		if (s_egfx_emacs_view_cls) {
			Method m_mm = class_getInstanceMethod(
				s_egfx_emacs_view_cls, @selector(mouseMoved:));
			Method m_sup_mm = class_getInstanceMethod(
				class_getSuperclass(s_egfx_emacs_view_cls), @selector(mouseMoved:));
			if (m_mm && m_mm != m_sup_mm) {
				s_egfx_orig_view_mouse_moved = (void (*)(id, SEL, NSEvent *))
					method_setImplementation(m_mm, (IMP) egfx_emacs_view_mouse_moved);
			}

			Method m_me = class_getInstanceMethod(
				s_egfx_emacs_view_cls, @selector(mouseExited:));
			Method m_sup_me = class_getInstanceMethod(
				class_getSuperclass(s_egfx_emacs_view_cls), @selector(mouseExited:));
			if (m_me && m_me != m_sup_me) {
				s_egfx_orig_view_mouse_exited = (void (*)(id, SEL, NSEvent *))
					method_setImplementation(m_me, (IMP) egfx_emacs_view_mouse_exited);
			}

			Method m_cr = class_getInstanceMethod(
				s_egfx_emacs_view_cls, @selector(addCursorRect:cursor:));
			if (m_cr) {
				IMP prev = method_getImplementation(m_cr);
				const char *types = method_getTypeEncoding(m_cr);
				s_egfx_orig_view_add_cursor_rect =
					(void (*)(id, SEL, NSRect, NSCursor *)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(addCursorRect:cursor:),
				                     (IMP) egfx_emacs_view_add_cursor_rect,
				                     types)) {
					s_egfx_orig_view_add_cursor_rect =
						(void (*)(id, SEL, NSRect, NSCursor *))
						method_setImplementation(
							m_cr, (IMP) egfx_emacs_view_add_cursor_rect);
				}
			}

			Method m_fr = class_getInstanceMethod(
				s_egfx_emacs_view_cls,
				@selector(firstRectForCharacterRange:actualRange:));
			if (m_fr) {
				IMP prev = method_getImplementation(m_fr);
				const char *types = method_getTypeEncoding(m_fr);
				s_egfx_orig_view_first_rect =
					(NSRect (*)(id, SEL, NSRange, NSRangePointer)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(firstRectForCharacterRange:actualRange:),
				                     (IMP) egfx_emacs_view_first_rect_for_char_range,
				                     types)) {
					s_egfx_orig_view_first_rect =
						(NSRect (*)(id, SEL, NSRange, NSRangePointer))
						method_setImplementation(
							m_fr, (IMP) egfx_emacs_view_first_rect_for_char_range);
				}
			}

			Method m_smt = class_getInstanceMethod(
				s_egfx_emacs_view_cls,
				@selector(setMarkedText:selectedRange:replacementRange:));
			if (m_smt) {
				IMP prev = method_getImplementation(m_smt);
				const char *types = method_getTypeEncoding(m_smt);
				s_egfx_orig_view_set_marked_text =
					(void (*)(id, SEL, id, NSRange, NSRange)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(setMarkedText:selectedRange:replacementRange:),
				                     (IMP) egfx_emacs_view_set_marked_text,
				                     types)) {
					s_egfx_orig_view_set_marked_text =
						(void (*)(id, SEL, id, NSRange, NSRange))
						method_setImplementation(
							m_smt, (IMP) egfx_emacs_view_set_marked_text);
				}
			}

			Method m_umt = class_getInstanceMethod(
				s_egfx_emacs_view_cls, @selector(unmarkText));
			if (m_umt) {
				IMP prev = method_getImplementation(m_umt);
				const char *types = method_getTypeEncoding(m_umt);
				s_egfx_orig_view_unmark_text = (void (*)(id, SEL)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(unmarkText),
				                     (IMP) egfx_emacs_view_unmark_text,
				                     types)) {
					s_egfx_orig_view_unmark_text =
						(void (*)(id, SEL))
						method_setImplementation(
							m_umt, (IMP) egfx_emacs_view_unmark_text);
				}
			}

			Method m_ins = class_getInstanceMethod(
				s_egfx_emacs_view_cls,
				@selector(insertText:replacementRange:));
			if (m_ins) {
				IMP prev = method_getImplementation(m_ins);
				const char *types = method_getTypeEncoding(m_ins);
				s_egfx_orig_view_insert_text =
					(void (*)(id, SEL, id, NSRange)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(insertText:replacementRange:),
				                     (IMP) egfx_emacs_view_insert_text,
				                     types)) {
					s_egfx_orig_view_insert_text =
						(void (*)(id, SEL, id, NSRange))
						method_setImplementation(
							m_ins, (IMP) egfx_emacs_view_insert_text);
				}
			}

			Ivar iv_pc = class_getInstanceVariable(
				s_egfx_emacs_view_cls, "processingCompose");
			if (iv_pc) {
				const char *enc = ivar_getTypeEncoding(iv_pc);
				if (enc && (enc[0] == 'B' || enc[0] == 'c') && enc[1] == '\0')
					s_egfx_ivar_processing_compose = iv_pc;
			}

			Method m_kd = class_getInstanceMethod(
				s_egfx_emacs_view_cls, @selector(keyDown:));
			if (m_kd) {
				IMP prev = method_getImplementation(m_kd);
				const char *types = method_getTypeEncoding(m_kd);
				s_egfx_orig_view_key_down =
					(void (*)(id, SEL, NSEvent *)) prev;
				if (!class_addMethod(s_egfx_emacs_view_cls,
				                     @selector(keyDown:),
				                     (IMP) egfx_emacs_view_key_down,
				                     types)) {
					s_egfx_orig_view_key_down =
						(void (*)(id, SEL, NSEvent *))
						method_setImplementation(
							m_kd, (IMP) egfx_emacs_view_key_down);
				}
			}
		}
	});
}

/* -------------------------------------------------------------------------
   Metal Host NSView (layer-backed CAMetalLayer)
   ------------------------------------------------------------------------- */

@interface EgfxHostView : NSView <NSTextInputClient>
@property (nonatomic, assign) egfx_host_t *host;
@property (nonatomic, strong) NSTrackingArea *hoverArea;
@property (nonatomic, strong) NSMutableAttributedString *markedAttr;
@property (nonatomic, assign) NSRange selectedRangeVal;
@property (nonatomic, assign) BOOL imeHandledEvent;
@property (nonatomic, assign) BOOL pointerInside;
@end

static void
egfx_macos_emit_utf8_chunks (egfx_surface_t *surf, egfx_event_type_t type,
                             const char *utf8, uint32_t code_first,
                             uint32_t code_cont, bool bracket_paste,
                             uint32_t clicks_val)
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
		bool last = (pos + chunk >= total);
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = type;
		if (bracket_paste) {
			ie.code = (first && last) ? 3u : (first ? 1u : (last ? 2u : 0u));
			ie.phase = first ? EGFX_PHASE_BEGIN : (last ? EGFX_PHASE_END : EGFX_PHASE_CHANGED);
		} else {
			ie.code = first ? code_first : code_cont;
			ie.clicks = clicks_val;
		}
		memcpy(ie.key_utf8, utf8 + pos, chunk);
		ie.key_utf8[chunk] = '\0';
		egfx_surface_push_event(surf, &ie);
		pos += chunk;
		first = false;
	}
}

@implementation EgfxHostView

- (BOOL)isOpaque
{
	return egfx_macos_host_is_opaque(_host);
}

- (void)updateTrackingAreas
{
	[super updateTrackingAreas];
	if (_hoverArea) {
		[self removeTrackingArea:_hoverArea];
		_hoverArea = nil;
	}
	egfx_host_t *h = _host;
	if (h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && h->last_pointer_mode != EGFX_POINTER_PASS_THROUGH) {
		NSTrackingAreaOptions opts =
			NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
			| NSTrackingCursorUpdate
			| NSTrackingActiveInActiveApp | NSTrackingInVisibleRect;
		_hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
		                                          options:opts
		                                            owner:self
		                                         userInfo:nil];
		[self addTrackingArea:_hoverArea];
	}
}

- (CALayer *)makeBackingLayer
{
	bool transparent = (_host && _host->surf) ? _host->surf->cfg.transparent : false;
	CAMetalLayer *ml = [CAMetalLayer layer];
	ml.device = egfx_macos_mtl_device();
	ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
	ml.framebufferOnly = YES;
	ml.opaque = !transparent;
	ml.backgroundColor = nil;
	ml.contentsGravity = kCAGravityTopLeft;
	ml.actions = @{
		@"bounds": [NSNull null],
		@"position": [NSNull null],
		@"frame": [NSNull null],
		@"contents": [NSNull null],
		@"contentsScale": [NSNull null],
		@"sublayers": [NSNull null],
	};
	ml.maximumDrawableCount = 3;
	CGColorSpaceRef srgb = egfx_macos_srgb_colorspace();
	if (srgb)
		ml.colorspace = srgb;
	if (@available(macOS 10.13, *)) {
		/* Keep CAMetalLayer synchronized to display VSync so QuartzCore /
		   WindowServer never tears or drops out of direct scanout on 60 Hz
		   Apple Silicon panels while sibling WKWebViews scroll.
		   Triple buffering (`maximumDrawableCount = 3') with non-blocking
		   `allowsNextDrawableTimeout = NO' prevents main-thread stalls. */
		ml.displaySyncEnabled = YES;
		ml.allowsNextDrawableTimeout = NO;
	}
	return ml;
}

- (NSView *)hitTest:(NSPoint)point
{
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return nil;
	if (h->last_pointer_mode != EGFX_POINTER_CAPTURE
	    && h->last_pointer_mode != EGFX_POINTER_LOCK)
		return nil;
	return [super hitTest:point];
}

- (BOOL)acceptsFirstResponder
{
	egfx_host_t *h = _host;
	return h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
		&& (h->last_keyboard_mode == EGFX_KEYBOARD_RAW
		    || h->last_keyboard_mode == EGFX_KEYBOARD_IME
		    || h->last_pointer_mode == EGFX_POINTER_LOCK);
}

- (BOOL)becomeFirstResponder
{
	egfx_host_t *h = _host;
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && (h->last_keyboard_mode == EGFX_KEYBOARD_RAW
	        || h->last_keyboard_mode == EGFX_KEYBOARD_IME
	        || h->last_pointer_mode == EGFX_POINTER_LOCK)) {
		egfx_gamepad_mark_focused(h->surf);
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_FOCUS_IN;
		egfx_surface_push_event(h->surf, &ie);
	}
	return YES;
}

- (BOOL)resignFirstResponder
{
	egfx_host_t *h = _host;
	if (h && h->pointer_locked)
		egfx_macos_set_pointer_lock(h, false);
	if (_markedAttr && _markedAttr.length > 0)
		[self unmarkText];
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && (h->last_keyboard_mode == EGFX_KEYBOARD_RAW
	        || h->last_keyboard_mode == EGFX_KEYBOARD_IME
	        || h->last_pointer_mode == EGFX_POINTER_LOCK)) {
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_FOCUS_OUT;
		egfx_surface_push_event(h->surf, &ie);
	}
	return YES;
}

- (BOOL)mouseDownCanMoveWindow { return NO; }

- (BOOL)acceptsFirstMouse:(NSEvent *)ev
{
	(void) ev;
	egfx_host_t *h = _host;
	return h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
		&& (h->last_pointer_mode == EGFX_POINTER_CAPTURE
		    || h->last_pointer_mode == EGFX_POINTER_LOCK
		    || h->last_keyboard_mode == EGFX_KEYBOARD_RAW
		    || h->last_keyboard_mode == EGFX_KEYBOARD_IME);
}

- (void)cursorUpdate:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire)
	    || h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
		return;
	EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
	if (!clip_view || !clip_view.window)
		return;
	NSPoint loc = ev ? ev.locationInWindow : [clip_view.window mouseLocationOutsideOfEventStream];
	if (egfx_macos_top_active_clip(clip_view.window, loc) != clip_view)
		return;
	NSCursor *cur = egfx_macos_cursor_for_kind(h->cursor_kind);
	if (cur)
		[cur set];
}

- (void)egfxDisplayLinkTick:(id)sender
{
	(void) sender;
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	if (!atomic_load_explicit(&h->visible, memory_order_acquire))
		return;
	if (!egfx_core_needs_redraw(h->surf))
		return;
	egfx_macos_present_visible(h);
}

- (void)egfxEmitPointer:(egfx_event_type_t)type event:(NSEvent *)ev button:(uint32_t)btn
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	double lx = p.x;
	double ly = self.bounds.size.height - p.y;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = type;
	ie.x = lx;
	ie.y = ly;
	if (type == EGFX_EV_POINTER_MOVE) {
		ie.dx = ev.deltaX;
		ie.dy = ev.deltaY;
	}
	ie.code = btn;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.clicks = (type == EGFX_EV_POINTER_DOWN || type == EGFX_EV_POINTER_UP)
		? (uint32_t) ev.clickCount : 0;

	egfx_mutex_lock(&h->surf->mu);
	h->surf->mouse_x = lx;
	h->surf->mouse_y = ly;
	if (type == EGFX_EV_POINTER_DOWN) h->surf->mouse_down = true;
	if (type == EGFX_EV_POINTER_UP)   h->surf->mouse_down = false;
	egfx_mutex_unlock(&h->surf->mu);

	egfx_surface_push_event(h->surf, &ie);
}

- (void)mouseDown:(NSEvent *)ev
{
	if (_host && _host->surf)
		egfx_gamepad_mark_focused(_host->surf);
	if (_host && (_host->last_keyboard_mode == EGFX_KEYBOARD_RAW
	              || _host->last_keyboard_mode == EGFX_KEYBOARD_IME
	              || _host->last_pointer_mode == EGFX_POINTER_LOCK) && self.window)
		[self.window makeFirstResponder:self];
	else if (_host && _host->last_keyboard_mode == EGFX_KEYBOARD_EMACS && self.window) {
		NSView *ev_view = egfx_macos_find_emacs_view(self.window);
		if (ev_view && self.window.firstResponder != ev_view)
			[self.window makeFirstResponder:ev_view];
	}
	if (_host && _host->last_pointer_mode == EGFX_POINTER_LOCK)
		egfx_macos_set_pointer_lock(_host, true);
	[self egfxEmitPointer:EGFX_EV_POINTER_DOWN event:ev button:1];
}

- (void)mouseUp:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:1];
}

- (void)rightMouseDown:(NSEvent *)ev
{
	if (_host && (_host->last_keyboard_mode == EGFX_KEYBOARD_RAW
	              || _host->last_keyboard_mode == EGFX_KEYBOARD_IME
	              || _host->last_pointer_mode == EGFX_POINTER_LOCK) && self.window)
		[self.window makeFirstResponder:self];
	else if (_host && _host->last_keyboard_mode == EGFX_KEYBOARD_EMACS && self.window) {
		NSView *ev_view = egfx_macos_find_emacs_view(self.window);
		if (ev_view && self.window.firstResponder != ev_view)
			[self.window makeFirstResponder:ev_view];
	}
	[self egfxEmitPointer:EGFX_EV_POINTER_DOWN event:ev button:3];
}

- (void)rightMouseUp:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:3];
}

- (void)rightMouseDragged:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:3];
}

- (void)otherMouseDown:(NSEvent *)ev
{
	uint32_t btn = (ev.buttonNumber == 2) ? 2u : (uint32_t) (ev.buttonNumber + 1);
	[self egfxEmitPointer:EGFX_EV_POINTER_DOWN event:ev button:btn];
}

- (void)otherMouseUp:(NSEvent *)ev
{
	uint32_t btn = (ev.buttonNumber == 2) ? 2u : (uint32_t) (ev.buttonNumber + 1);
	[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:btn];
}

- (void)otherMouseDragged:(NSEvent *)ev
{
	uint32_t btn = (ev.buttonNumber == 2) ? 2u : (uint32_t) (ev.buttonNumber + 1);
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:btn];
}

- (void)mouseDragged:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		NSCursor *cur = egfx_macos_cursor_for_kind(h->cursor_kind);
		if (cur)
			[cur set];
	}
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:1];
}

- (void)mouseMoved:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !atomic_load_explicit(&h->visible, memory_order_acquire))
		return;
	/* If an earlier mouseUp: was lost (e.g. across a window divider resize or
	   focus handoff), synthesize a clean release before normal hover tracking. */
	if (h->surf && [NSEvent pressedMouseButtons] == 0) {
		bool stuck_down = false;
		egfx_mutex_lock(&h->surf->mu);
		if (h->surf->mouse_down) {
			h->surf->mouse_down = false;
			stuck_down = true;
		}
		egfx_mutex_unlock(&h->surf->mu);
		if (stuck_down)
			[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:1];
	}
	EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
	if (clip_view && !h->pointer_locked) {
		if (!clip_view.window
		    || egfx_macos_top_active_clip(clip_view.window, ev.locationInWindow) != clip_view) {
			if (_pointerInside) {
				_pointerInside = NO;
				[self egfxEmitPointer:EGFX_EV_POINTER_LEAVE event:ev button:0];
			}
			return;
		}
	}
	_pointerInside = YES;
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:0];
}

- (void)mouseExited:(NSEvent *)ev
{
	_pointerInside = NO;
	egfx_host_t *h = _host;
	if (h && h->surf && [NSEvent pressedMouseButtons] == 0) {
		egfx_mutex_lock(&h->surf->mu);
		h->surf->mouse_down = false;
		egfx_mutex_unlock(&h->surf->mu);
	}
	[self egfxEmitPointer:EGFX_EV_POINTER_LEAVE event:ev button:0];
}

- (void)scrollWheel:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	BOOL is_momentum = (ev.phase == NSEventPhaseNone
	                    && ev.momentumPhase != NSEventPhaseNone);
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = EGFX_EV_WHEEL;
	ie.x = p.x;
	ie.y = self.bounds.size.height - p.y;
	ie.dx = ev.scrollingDeltaX;
	ie.dy = ev.scrollingDeltaY;
	ie.code = ev.hasPreciseScrollingDeltas ? 1u : 0u;
	ie.clicks = is_momentum ? 1 : 0;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.phase = egfx_macos_phase(is_momentum ? ev.momentumPhase : ev.phase);
	egfx_surface_push_event(h->surf, &ie);
}

- (void)magnifyWithEvent:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = EGFX_EV_PINCH;
	ie.x = p.x;
	ie.y = self.bounds.size.height - p.y;
	ie.dx = 1.0 + ev.magnification;
	ie.dy = ev.magnification;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.phase = egfx_macos_phase(ev.phase);
	egfx_surface_push_event(h->surf, &ie);
}

- (void)egfxEmitKey:(egfx_event_type_t)type event:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = type;
	ie.code = egfx_key_from_macos(ev.keyCode);
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.clicks = (type == EGFX_EV_KEY_DOWN && ev.isARepeat) ? 1u : 0u;
	NSString *chars = ev.charactersIgnoringModifiers;
	if (chars && chars.length > 0) {
		const char *utf8 = [chars UTF8String];
		if (utf8)
			strncpy(ie.key_utf8, utf8, sizeof(ie.key_utf8) - 1);
	}
	egfx_surface_push_event(h->surf, &ie);
}

- (BOOL)hasMarkedText
{
	return _markedAttr != nil && _markedAttr.length > 0;
}

- (NSRange)markedRange
{
	return (_markedAttr != nil && _markedAttr.length > 0)
		? NSMakeRange(0, _markedAttr.length)
		: NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange
{
	return _selectedRangeVal;
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange
{
	(void) replacementRange;
	NSString *plain = [string isKindOfClass:[NSAttributedString class]]
		? [(NSAttributedString *) string string]
		: ([string isKindOfClass:[NSString class]] ? (NSString *) string : @"");
	if (!_markedAttr)
		_markedAttr = [[NSMutableAttributedString alloc] init];
	[_markedAttr replaceCharactersInRange:NSMakeRange(0, _markedAttr.length)
	                           withString:(plain ?: @"")];
	_selectedRangeVal = selectedRange;
	_imeHandledEvent = YES;
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	if (_markedAttr.length == 0) {
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_IME_PREEDIT;
		ie.code = 0;
		egfx_surface_push_event(h->surf, &ie);
	} else {
		NSString *ms = [_markedAttr string];
		const char *utf8 = [ms UTF8String];
		if (utf8 && utf8[0]) {
			uint32_t cur_chars = egfx_macos_utf16_to_codepoints(ms, selectedRange.location);
			egfx_macos_emit_utf8_chunks(h->surf, EGFX_EV_IME_PREEDIT,
			                            utf8, 1u, 2u, false, cur_chars);
		}
	}
}

- (void)unmarkText
{
	if (_markedAttr)
		[_markedAttr replaceCharactersInRange:NSMakeRange(0, _markedAttr.length)
		                           withString:@""];
	_selectedRangeVal = NSMakeRange(0, 0);
	egfx_host_t *h = _host;
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = EGFX_EV_IME_PREEDIT;
		ie.code = 0;
		egfx_surface_push_event(h->surf, &ie);
	}
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText
{
	return @[];
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                actualRange:(NSRangePointer)actualRange
{
	(void) range;
	if (actualRange)
		*actualRange = NSMakeRange(NSNotFound, 0);
	return nil;
}

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange
{
	(void) replacementRange;
	NSString *plain = [string isKindOfClass:[NSAttributedString class]]
		? [(NSAttributedString *) string string]
		: ([string isKindOfClass:[NSString class]] ? (NSString *) string : @"");
	if (_markedAttr && _markedAttr.length > 0)
		[self unmarkText];
	_imeHandledEvent = YES;
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	const char *utf8 = plain ? [plain UTF8String] : NULL;
	if (utf8 && utf8[0])
		egfx_macos_emit_utf8_chunks(h->surf, EGFX_EV_TEXT_INPUT,
		                            utf8, 0u, 0u, false, 0u);
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point
{
	(void) point;
	return 0;
}

- (NSRect)firstRectForCharacterRange:(NSRange)range
                         actualRange:(NSRangePointer)actualRange
{
	if (actualRange)
		*actualRange = range;
	double cx = 12.0, cy = 24.0, cw = 8.0, ch = 18.0;
	egfx_host_t *h = _host;
	if (h && h->ime_spot_active && self.window && self.window.contentView)
		return egfx_macos_ime_spot_screen_rect(self.window, h);
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && h->surf->vtable && h->surf->vtable->call && h->surf->provider_user) {
		egfx_val_t val;
		memset(&val, 0, sizeof val);
		char err[64] = {0};
		if (h->surf->vtable->call(h->surf->provider_user, "ime-cursor-rect",
		                          NULL, 0, &val, err, sizeof err)
		    && val.kind == EGFX_VAL_FLOAT_ARRAY
		    && val.as.f32.ptr && val.as.f32.len >= 4) {
			cx = val.as.f32.ptr[0];
			cy = val.as.f32.ptr[1];
			cw = val.as.f32.ptr[2];
			ch = val.as.f32.ptr[3];
		}
		egfx_val_free(&val);
	}
	double bh = self.bounds.size.height;
	NSRect local = NSMakeRect(cx, fmax(0.0, bh - cy - ch), fmax(cw, 2.0), fmax(ch, 14.0));
	NSRect winRect = [self convertRect:local toView:nil];
	return self.window ? [self.window convertRectToScreen:winRect] : winRect;
}

- (void)doCommandBySelector:(SEL)selector
{
	(void) selector;
}

- (void)keyDown:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && h->last_keyboard_mode == EGFX_KEYBOARD_IME) {
		uint32_t key = egfx_key_from_macos(ev.keyCode);
		uint32_t mods = egfx_macos_modifiers(ev.modifierFlags);
		BOOL composing = [self hasMarkedText];

		/* Seamless Emacs command & navigation passthrough in `:key-mode ime':
		   - `C-x', `C-h', `C-s', `C-y' (Emacs prefixes, history search, kill-ring yank)
		   - All `Super/Cmd' chords except `Cmd+C' / `Cmd+V' / `Cmd+A'
		   - All `Ctrl+Meta' chords
		   - All `Meta/Opt' chords (`M-o' ace-window, `M-x', `M-:', `M-0..9', `M-v', etc.)
		     except shell-readline editing keys (`M-b/f/d/Backspace/Enter/.') and `M-w'
		     while a terminal mouse selection is active. */
		if (!composing && self.window) {
			BOOL is_emacs_ctrl = (mods == EGFX_MOD_CTRL
			                      && (key == EGFX_KEY_X
			                          || key == EGFX_KEY_H
			                          || key == EGFX_KEY_S
			                          || key == EGFX_KEY_Y));
			BOOL is_cmd = ((mods & EGFX_MOD_SUPER) != 0
			               && !(mods == EGFX_MOD_SUPER
			                    && (key == EGFX_KEY_C || key == EGFX_KEY_V || key == EGFX_KEY_A)));
			BOOL is_ctrl_meta = ((mods & (EGFX_MOD_CTRL | EGFX_MOD_ALT))
			                     == (EGFX_MOD_CTRL | EGFX_MOD_ALT));
			BOOL is_term_meta = (mods == EGFX_MOD_ALT
			                     && (key == EGFX_KEY_B
			                         || key == EGFX_KEY_F
			                         || key == EGFX_KEY_D
			                         || key == EGFX_KEY_BACKSPACE
			                         || key == EGFX_KEY_ENTER
			                         || key == EGFX_KEY_PERIOD));
			BOOL is_mw_with_sel = NO;
			if (mods == EGFX_MOD_ALT && key == EGFX_KEY_W
			    && h->surf->vtable && h->surf->vtable->call && h->surf->provider_user) {
				egfx_val_t sval;
				memset(&sval, 0, sizeof sval);
				char serr[32] = {0};
				if (h->surf->vtable->call(h->surf->provider_user, "has-selection",
				                          NULL, 0, &sval, serr, sizeof serr)
				    && sval.kind == EGFX_VAL_BOOL && sval.as.b)
					is_mw_with_sel = YES;
				egfx_val_free(&sval);
			}
			BOOL is_emacs_meta = ((mods & EGFX_MOD_ALT) != 0
			                      && (mods & (EGFX_MOD_CTRL | EGFX_MOD_SUPER)) == 0
			                      && !is_term_meta && !is_mw_with_sel);
			if (is_emacs_ctrl || is_cmd || is_ctrl_meta || is_emacs_meta) {
				egfx_macos_restore_emacs_focus(self);
				NSResponder *fr = self.window.firstResponder;
				if (fr && fr != self)
					[fr keyDown:ev];
				return;
			}
			if (mods == EGFX_MOD_SUPER && key == EGFX_KEY_V) {
				NSString *clip = [[NSPasteboard generalPasteboard]
				                  stringForType:NSPasteboardTypeString];
				const char *utf8 = clip ? [clip UTF8String] : NULL;
				if (utf8 && utf8[0])
					egfx_macos_emit_utf8_chunks(h->surf, EGFX_EV_TEXT_INPUT,
					                            utf8, 0u, 0u, true, 0u);
				return;
			}
		}

		BOOL nav_or_special =
			(key == EGFX_KEY_ENTER || key == EGFX_KEY_ESCAPE
			 || key == EGFX_KEY_BACKSPACE || key == EGFX_KEY_TAB
			 || (key >= EGFX_KEY_F1 && key <= EGFX_KEY_UP));

		if (composing
		    || ((mods & (EGFX_MOD_CTRL | EGFX_MOD_ALT | EGFX_MOD_SUPER)) == 0
		        && !nav_or_special)) {
			_imeHandledEvent = NO;
			NSTextInputContext *ic = self.inputContext;
			BOOL consumed = ic ? [ic handleEvent:ev] : NO;
			if (consumed || _imeHandledEvent)
				return;
		}

		[self egfxEmitKey:EGFX_EV_KEY_DOWN event:ev];
		return;
	}

	/* Raw game mode: never trap core Emacs system chords (`C-x', `C-g', `C-h',
	   `M-x', `M-:', `C-M-*', and macOS `Cmd+*').  Release pointer lock, clear
	   any latched raw modifiers, hand focus back to Emacs, and forward the key
	   so `C-x k', `C-g', `M-x', and window commands work on the first press. */
	if (h && h->surf && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && self.window) {
		uint32_t rkey = egfx_key_from_macos(ev.keyCode);
		uint32_t rmods = egfx_macos_modifiers(ev.modifierFlags);
		BOOL raw_emacs_escape =
			(rmods == EGFX_MOD_CTRL
			 && (rkey == EGFX_KEY_X || rkey == EGFX_KEY_G || rkey == EGFX_KEY_H))
			|| ((rmods & EGFX_MOD_SUPER) != 0)
			|| (rmods == EGFX_MOD_ALT && rkey == EGFX_KEY_X)
			|| (rmods == (EGFX_MOD_ALT | EGFX_MOD_SHIFT) && rkey == EGFX_KEY_SEMICOLON)
			|| ((rmods & (EGFX_MOD_CTRL | EGFX_MOD_ALT)) == (EGFX_MOD_CTRL | EGFX_MOD_ALT));
		if (raw_emacs_escape) {
			if (h->pointer_locked)
				egfx_macos_set_pointer_lock(h, false);
			static const uint32_t mod_keys[] = {
				EGFX_KEY_LCTRL, EGFX_KEY_RCTRL,
				EGFX_KEY_LALT, EGFX_KEY_RALT,
				EGFX_KEY_LSHIFT, EGFX_KEY_RSHIFT
			};
			for (size_t mi = 0; mi < sizeof(mod_keys) / sizeof(mod_keys[0]); mi++) {
				egfx_input_event_t rel;
				memset(&rel, 0, sizeof rel);
				rel.type = EGFX_EV_KEY_UP;
				rel.code = mod_keys[mi];
				egfx_surface_push_event(h->surf, &rel);
			}
			egfx_macos_restore_emacs_focus(self);
			NSResponder *fr = self.window.firstResponder;
			if (fr && fr != self)
				[fr keyDown:ev];
			return;
		}
	}

	[self egfxEmitKey:EGFX_EV_KEY_DOWN event:ev];
	/* Escape without modifiers releases pointer lock and yields focus back
	   to Emacs so users are never trapped inside a game surface. */
	if (egfx_key_from_macos(ev.keyCode) == EGFX_KEY_ESCAPE
	    && egfx_macos_modifiers(ev.modifierFlags) == 0 && self.window) {
		if (_host && _host->pointer_locked)
			egfx_macos_set_pointer_lock(_host, false);
		egfx_macos_restore_emacs_focus(self);
	}
}

- (void)keyUp:(NSEvent *)ev
{
	[self egfxEmitKey:EGFX_EV_KEY_UP event:ev];
}

- (void)flagsChanged:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || h->last_keyboard_mode != EGFX_KEYBOARD_RAW)
		return;
	uint32_t key = egfx_key_from_macos(ev.keyCode);
	if (key == EGFX_KEY_UNKNOWN)
		return;
	NSEventModifierFlags flags = ev.modifierFlags;
	bool down = false;
	if (key == EGFX_KEY_LSHIFT || key == EGFX_KEY_RSHIFT)
		down = (flags & NSEventModifierFlagShift) != 0;
	else if (key == EGFX_KEY_LCTRL || key == EGFX_KEY_RCTRL)
		down = (flags & NSEventModifierFlagControl) != 0;
	else if (key == EGFX_KEY_LALT || key == EGFX_KEY_RALT)
		down = (flags & NSEventModifierFlagOption) != 0;
	else if (key == EGFX_KEY_LSUPER || key == EGFX_KEY_RSUPER)
		down = (flags & NSEventModifierFlagCommand) != 0;
	else
		return;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = down ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
	ie.code = key;
	ie.modifiers = egfx_macos_modifiers(flags);
	egfx_surface_push_event(h->surf, &ie);
}

@end

/* -------------------------------------------------------------------------
   Metal draw helper, window lookup, Z-order sorting, hole mask, timer
   ------------------------------------------------------------------------- */

static void
egfx_macos_present_visible (egfx_host_t *h)
{
	if (!h || !h->surf
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	@autoreleasepool {
		CAMetalLayer *ml = (__bridge CAMetalLayer *) h->layer_ref;
		if (!ml)
			return;
		CGSize sz = ml.bounds.size;
		if (sz.width < 1.0 || sz.height < 1.0) {
			sz.width = (CGFloat) h->last_w;
			sz.height = (CGFloat) h->last_h;
		}
		CGFloat s = ml.contentsScale > 0.0
			? ml.contentsScale
			: (CGFloat) (h->last_scale > 0.0 ? h->last_scale : 1.0);
		int pw = (int) llround(sz.width * s);
		int ph = (int) llround(sz.height * s);
		if (pw <= 0 || ph <= 0)
			return;
		if ((int) llround(ml.drawableSize.width) != pw
		    || (int) llround(ml.drawableSize.height) != ph)
			ml.drawableSize = CGSizeMake((CGFloat) pw, (CGFloat) ph);

		egfx_mutex_lock(&h->surf->mu);
		h->surf->phys_w = pw;
		h->surf->phys_h = ph;
		h->surf->scale = (double) s;
		egfx_mutex_unlock(&h->surf->mu);

		enum { EGFX_MACOS_MAX_BUSY_RETRIES = 4 };
		egfx_render_status_t st = egfx_core_render_surface(h->surf, pw, ph);
		if (st == EGFX_RENDER_PRESENTED) {
			atomic_store_explicit(&h->busy_retries, 0, memory_order_release);
			atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
		} else if (st == EGFX_RENDER_BUSY
		           && atomic_load_explicit(&h->visible, memory_order_acquire)
		           && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			int retry = atomic_fetch_add_explicit(&h->busy_retries, 1, memory_order_acq_rel);
			if (retry < EGFX_MACOS_MAX_BUSY_RETRIES
			    && atomic_exchange_explicit(&h->pending_redraw, 1, memory_order_acq_rel) == 0) {
				/* Drawable pool was momentarily busy (allowsNextDrawableTimeout=NO):
				   schedule a bounded 8ms retry on the main queue instead of stalling Emacs. */
				egfx_surface_t *surf = h->surf;
				egfx_surface_retain(surf);
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC),
				               dispatch_get_main_queue(), ^{
					if (!atomic_load_explicit(&surf->destroyed, memory_order_acquire)
					    && surf->host == h
					    && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
						atomic_store_explicit(&h->pending_redraw, 0, memory_order_release);
						if (atomic_load_explicit(&h->visible, memory_order_acquire))
							egfx_macos_present_visible(h);
					}
					egfx_surface_release(surf);
				});
			}
		}
	}
}

static NSWindow *
egfx_macos_find_window (uint64_t window_id,
                        const char *title_hint,
                        double outer_left, double outer_top,
                        double content_w, double content_h,
                        bool is_child)
{
	if (!NSApp)
		return nil;
	NSArray<NSWindow *> *wins = [NSApp windows];
	if (!wins || wins.count == 0)
		return nil;

	if (window_id > 0) {
		for (NSWindow *w in wins) {
			if (w && w.contentView && (uint64_t) w.windowNumber == window_id)
				return w;
		}
	}

	NSScreen *primary = [[NSScreen screens] firstObject];
	CGFloat primary_h = primary ? primary.frame.size.height : 0.0;
	NSString *hint = (title_hint && title_hint[0])
		? [NSString stringWithUTF8String:title_hint] : nil;

	NSWindow *best = nil;
	double best_score = 1e18;
	for (NSWindow *w in wins) {
		if (!w || !w.contentView)
			continue;
		bool w_child = (w.parentWindow != nil);
		if (w_child != is_child)
			continue;
		if (!w.isVisible && !w.isMiniaturized)
			continue;
		NSRect wf = w.frame;
		NSSize cv = w.contentView.bounds.size;
		if (cv.width < 16.0 || cv.height < 16.0)
			continue;

		double win_left = wf.origin.x;
		double win_top = primary_h > 0.0
			? (primary_h - (wf.origin.y + wf.size.height))
			: wf.origin.y;
		double score = fabs(cv.width - content_w) * 2.0
			+ fabs(cv.height - content_h) * 2.0
			+ fabs(win_left - outer_left)
			+ fabs(win_top - outer_top);
		if (hint && w.title && [w.title isEqualToString:hint])
			score -= 1000.0;
		if (w.isKeyWindow)
			score -= 5.0;
		if (score < best_score) {
			best_score = score;
			best = w;
		}
	}
	if (!best && !is_child)
		best = [NSApp keyWindow] ?: [wins firstObject];
	return best;
}

static NSComparisonResult
egfx_macos_z_cmp (__kindof NSView *a, __kindof NSView *b, void *ctx)
{
	(void) ctx;
	bool a_egfx = [a isKindOfClass:[EgfxClipView class]];
	bool b_egfx = [b isKindOfClass:[EgfxClipView class]];
	if (!a_egfx && !b_egfx) return NSOrderedSame;
	if (!a_egfx && b_egfx)  return NSOrderedAscending;
	if (a_egfx && !b_egfx)  return NSOrderedDescending;
	EgfxClipView *ca = (EgfxClipView *) a;
	EgfxClipView *cb = (EgfxClipView *) b;
	bool a_nc = ca.host ? ca.host->native_container : false;
	bool b_nc = cb.host ? cb.host->native_container : false;
	if (a_nc != b_nc)
		return a_nc ? NSOrderedAscending : NSOrderedDescending;
	NSInteger za = ca.zOrder;
	NSInteger zb = cb.zOrder;
	if (za < zb) return NSOrderedAscending;
	if (za > zb) return NSOrderedDescending;
	return NSOrderedSame;
}

static void
egfx_macos_sort_z_order (NSView *cv)
{
	if (!cv)
		return;
	[cv sortSubviewsUsingFunction:egfx_macos_z_cmp context:NULL];
}

static void
egfx_macos_apply_hole_mask (EgfxClipView *clip_view, double vw, double vh,
                            const egfx_rect_t *holes, int hole_count)
{
	if (!clip_view || !clip_view.layer)
		return;
	if (hole_count <= 0) {
		clip_view.layer.mask = nil;
		return;
	}
	if (hole_count > EGFX_MAX_HOLES)
		hole_count = EGFX_MAX_HOLES;
	CAShapeLayer *mask = [clip_view.layer.mask isKindOfClass:[CAShapeLayer class]]
		? (CAShapeLayer *) clip_view.layer.mask : [CAShapeLayer layer];
	mask.actions = @{
		@"path": [NSNull null],
		@"bounds": [NSNull null],
		@"position": [NSNull null],
		@"frame": [NSNull null],
		@"fillRule": [NSNull null],
	};
	mask.frame = CGRectMake(0, 0, (CGFloat) vw, (CGFloat) vh);
	if (@available(macOS 13.0, *)) {
		CGPathRef acc = CGPathCreateWithRect(CGRectMake(0, 0, (CGFloat) vw, (CGFloat) vh), NULL);
		for (int i = 0; i < hole_count && acc; i++) {
			double hy = vh - holes[i].y - holes[i].h;
			CGPathRef hole = CGPathCreateWithRect(
				CGRectMake((CGFloat) holes[i].x, (CGFloat) hy,
				           (CGFloat) holes[i].w, (CGFloat) holes[i].h),
				NULL);
			CGPathRef next = CGPathCreateCopyBySubtractingPath(acc, hole, false);
			CGPathRelease(hole);
			if (next) {
				CGPathRelease(acc);
				acc = next;
			}
		}
		mask.fillRule = kCAFillRuleNonZero;
		mask.path = acc;
		if (acc)
			CGPathRelease(acc);
	} else {
		CGMutablePathRef path = CGPathCreateMutable();
		CGPathAddRect(path, NULL, CGRectMake(0, 0, (CGFloat) vw, (CGFloat) vh));
		for (int i = 0; i < hole_count; i++) {
			double hy = vh - holes[i].y - holes[i].h;
			CGPathAddRect(path, NULL, CGRectMake((CGFloat) holes[i].x, (CGFloat) hy,
			                                     (CGFloat) holes[i].w, (CGFloat) holes[i].h));
		}
		mask.fillRule = kCAFillRuleEvenOdd;
		mask.path = path;
		CGPathRelease(path);
	}
	if (clip_view.layer.mask != mask)
		clip_view.layer.mask = mask;
}

static void
egfx_macos_stop_timer (egfx_host_t *h)
{
	if (!h)
		return;
	if (h->display_link_ref) {
		if (@available(macOS 14.0, *)) {
			CADisplayLink *dl = (__bridge_transfer CADisplayLink *) h->display_link_ref;
			[dl invalidate];
		} else {
			CFRelease(h->display_link_ref);
		}
		h->display_link_ref = NULL;
	}
	if (h->pace_timer) {
		dispatch_source_cancel(h->pace_timer);
		h->pace_timer = nil;
	}
	h->timer_running = false;
}

static void
egfx_macos_update_timer (egfx_host_t *h, bool want_vis, egfx_pacing_t pacing, double max_fps)
{
	bool need_timer = want_vis && (pacing == EGFX_PACING_VSYNC);
	double fps = (max_fps > 0.0 && max_fps <= 240.0) ? max_fps : 60.0;
	if (!need_timer) {
		egfx_macos_stop_timer(h);
		return;
	}
	if (h->timer_running && fabs(h->timer_fps - fps) < 0.5)
		return;
	egfx_macos_stop_timer(h);

	if (@available(macOS 14.0, *)) {
		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		if (view && view.window) {
			CADisplayLink *dl = [view displayLinkWithTarget:view
			                                       selector:@selector(egfxDisplayLinkTick:)];
			if (dl) {
				float f = (float) fps;
				dl.preferredFrameRateRange = CAFrameRateRangeMake(
					f > 30.0f ? f * 0.5f : f, f, f);
				[dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
				h->display_link_ref = CFBridgingRetain(dl);
				h->timer_running = true;
				h->timer_fps = fps;
				return;
			}
		}
	}

	egfx_surface_t *surf = h->surf;
	egfx_surface_retain(surf);
	uint64_t interval_ns = (uint64_t) llround(1e9 / fps);
	dispatch_source_t timer = dispatch_source_create(
		DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
	                          interval_ns, interval_ns / 8);
	dispatch_source_set_event_handler(timer, ^{
		if (atomic_load_explicit(&surf->destroyed, memory_order_acquire)
		    || surf->host != h
		    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
			return;
		if (!atomic_load_explicit(&h->visible, memory_order_acquire))
			return;
		if (!egfx_core_needs_redraw(surf))
			return;
		egfx_macos_present_visible(h);
	});
	dispatch_source_set_cancel_handler(timer, ^{
		egfx_surface_release(surf);
	});
	h->pace_timer = timer;
	h->timer_running = true;
	h->timer_fps = fps;
	dispatch_resume(timer);
}

static void
egfx_macos_init_clip_view (EgfxClipView *clip_view, egfx_host_t *h,
                           const egfx_surface_t *surf)
{
	clip_view.host = h;
	clip_view.zOrder = surf->cfg.z_index;
	clip_view.autoresizingMask = NSViewNotSizable;
	clip_view.wantsLayer = YES;
	if (@available(macOS 14.0, *))
		clip_view.clipsToBounds = YES;
	if (clip_view.layer) {
		clip_view.layer.masksToBounds = YES;
		clip_view.layer.actions = @{
			@"position": [NSNull null],
			@"bounds": [NSNull null],
			@"frame": [NSNull null],
			@"hidden": [NSNull null],
			@"opacity": [NSNull null],
			@"mask": [NSNull null],
			@"sublayers": [NSNull null],
		};
	}
	clip_view.trackingSuspended = h->native_container ? YES : NO;
	clip_view.hidden = YES;
}

/* -------------------------------------------------------------------------
   Public platform host entry points
   ------------------------------------------------------------------------- */

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out)
		return;
	out->platform = EGFX_PLATFORM_MACOS;
	out->platform_name = "darwin";
	out->display_name = "cocoa";
	out->gpu_api_name = "metal";
	out->supports_transparent = true;
	out->supports_region_mask = true;
	out->supports_gestures = true;
	out->supports_capture_keys = true;
	out->supports_pointer_lock = true;
	out->supports_gamepad = egfx_gamepad_os_supported();
}

bool
egfx_host_platform_available (void)
{
	@autoreleasepool {
		if (!egfx_macos_mtl_device() || !NSApp)
			return false;
		NSArray<NSWindow *> *wins = [NSApp windows];
		return wins && wins.count > 0;
	}
}

bool
egfx_host_native_container_available (void)
{
	@autoreleasepool {
		if (!NSApp)
			return false;
		NSArray<NSWindow *> *wins = [NSApp windows];
		return wins && wins.count > 0;
	}
}

static bool
egfx_macos_init_container (egfx_host_t *h, egfx_surface_t *surf)
{
	EgfxClipView *clip_view = [[EgfxClipView alloc] initWithFrame:NSZeroRect];
	egfx_macos_init_clip_view(clip_view, h, surf);
	h->clip_view_ref = CFBridgingRetain(clip_view);

	egfx_gpu_desc_t gpu_desc;
	memset(&gpu_desc, 0, sizeof gpu_desc);
	gpu_desc.api = EGFX_GPU_NONE;
	surf->gpu_desc = gpu_desc;
	surf->gpu_ready = true;

	if (surf->vtable && surf->vtable->create) {
		void *user = surf->vtable->create(
			surf, egfx_get_host_api(), &gpu_desc, surf->init_args);
		if (!user)
			return false;
		surf->provider_user = user;
	}
	return true;
}

static bool
egfx_macos_init_metal (egfx_host_t *h, egfx_surface_t *surf)
{
	id<MTLDevice> dev = egfx_macos_mtl_device();
	if (!dev)
		return false;

	EgfxClipView *clip_view = [[EgfxClipView alloc] initWithFrame:NSZeroRect];
	egfx_macos_init_clip_view(clip_view, h, surf);

	EgfxHostView *view = [[EgfxHostView alloc] initWithFrame:NSZeroRect];
	view.host = h;
	view.autoresizingMask = NSViewNotSizable;
	view.wantsLayer = YES;
	CALayer *layer = view.layer;
	if (!layer || ![layer isKindOfClass:[CAMetalLayer class]]) {
		view.host = NULL;
		clip_view.host = NULL;
		return false;
	}

	[clip_view addSubview:view];
	h->clip_view_ref = CFBridgingRetain(clip_view);
	h->host_view_ref = CFBridgingRetain(view);
	h->layer_ref = CFBridgingRetain(layer);

	egfx_gpu_desc_t gpu_desc;
	memset(&gpu_desc, 0, sizeof gpu_desc);
	gpu_desc.api = EGFX_GPU_METAL;
	gpu_desc.metal_device = (__bridge void *) dev;
	gpu_desc.metal_layer = (__bridge void *) layer;
	surf->gpu_desc = gpu_desc;

	void *user = NULL;
	if (surf->vtable && surf->vtable->create) {
		user = surf->vtable->create(
			surf, egfx_get_host_api(), &gpu_desc, surf->init_args);
		if (!user) {
			view.host = NULL;
			clip_view.host = NULL;
			return false;
		}
	}

	surf->provider_user = user;
	surf->gpu_ready = true;
	return true;
}

static int g_sync_batch_depth = 0;
static NSMutableArray<CAMetalLayer *> *g_sync_batch_tx_layers = nil;

static void
egfx_macos_schedule_tx_layers_reset (NSArray<CAMetalLayer *> *layers)
{
	if (!layers || layers.count == 0)
		return;
	NSArray<CAMetalLayer *> *snap = [layers copy];
	/* Defer clearing `presentsWithTransaction' until AFTER CoreAnimation commits
	   the enclosing implicit/explicit CATransaction to WindowServer.  A bare
	   `dispatch_async(main_queue)' can run inside CFRunLoop BEFORE CoreAnimation's
	   `kCFRunLoopBeforeWaiting' commit observer, desynchronizing scrim and popup
	   drawables by a VSync frame. */
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	[CATransaction setCompletionBlock:^{
		dispatch_async(dispatch_get_main_queue(), ^{
			for (CAMetalLayer *ml in snap)
				ml.presentsWithTransaction = NO;
		});
	}];
	[CATransaction commit];
}

void
egfx_host_sync_batch_begin (void)
{
	g_sync_batch_depth++;
}

void
egfx_host_sync_batch_end (void)
{
	if (g_sync_batch_depth <= 0)
		return;
	if (--g_sync_batch_depth == 0) {
		@autoreleasepool {
			if (g_sync_batch_tx_layers && g_sync_batch_tx_layers.count > 0) {
				egfx_macos_schedule_tx_layers_reset(g_sync_batch_tx_layers);
				[g_sync_batch_tx_layers removeAllObjects];
			}
		}
	}
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	if (!surf)
		return NULL;
	@autoreleasepool {
		egfx_macos_install_emacs_hooks();
		egfx_host_t *h = calloc(1, sizeof *h);
		if (!h)
			return NULL;
		h->surf = surf;
		h->native_container = surf->native_container;
		egfx_host_fsm_init(&h->fsm);
		surf->host = h;
		atomic_init(&h->destroyed, 0);
		atomic_init(&h->visible, 0);
		atomic_init(&h->pending_redraw, 0);
		atomic_init(&h->busy_retries, 0);
		h->last_opacity = -1.0;
		h->last_corner = -1.0;
		h->last_z = surf->cfg.z_index;
		h->last_transparent = surf->cfg.transparent;
		h->last_pointer_mode = surf->cfg.pointer_mode;
		h->last_keyboard_mode = surf->cfg.keyboard_mode;

		bool ok = h->native_container
			? egfx_macos_init_container(h, surf)
			: egfx_macos_init_metal(h, surf);
		if (!ok) {
			surf->host = NULL;
			egfx_host_destroy(h);
			return NULL;
		}
		return h;
	}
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
	@autoreleasepool {
		EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		CAMetalLayer *ml = (__bridge CAMetalLayer *) h->layer_ref;
		if (!clip_view || (!h->native_container && (!view || !ml)))
			return false;

		egfx_host_resolved_target_t rt;
		egfx_host_resolve_target(target, false, false, &rt);

		bool want_vis = egfx_host_fsm_want_mapped(cfg, rt.offset_x, rt.offset_y);
		bool prev_vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;

		bool ptr_changed = (h->last_pointer_mode != cfg->pointer_mode);
		h->last_pointer_mode = cfg->pointer_mode;
		h->last_keyboard_mode = cfg->keyboard_mode;
		if (cfg->pointer_mode != EGFX_POINTER_LOCK && h->pointer_locked)
			egfx_macos_set_pointer_lock(h, false);
		if (ptr_changed && view)
			[view updateTrackingAreas];

		egfx_host_plan_t plan;
		if (!want_vis) {
			h->ime_spot_active = false;
			egfx_host_fsm_evaluate(
				&h->fsm, cfg, rt.offset_x, rt.offset_y,
				h->fsm.parent_token, h->fsm.scale_x, h->fsm.scale_y, &plan);
			if (h->pointer_locked)
				egfx_macos_set_pointer_lock(h, false);
			if (!h->native_container)
				egfx_macos_update_timer(h, false, cfg->pacing, cfg->max_fps);
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			egfx_macos_restore_emacs_focus(clip_view);
			NSWindow *prev_win = clip_view.window;
			bool was_shown = prev_vis || !clip_view.isHidden;
			if (h->native_container)
				egfx_macos_set_clip_tracking_suspended(clip_view, YES);
			if (!clip_view.isHidden) {
				if (h->native_container)
					egfx_macos_abort_native_tooltips();
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				clip_view.hidden = YES;
				[CATransaction commit];
			}
			if (was_shown && prev_win)
				egfx_macos_invalidate_emacs_cursor_rects(prev_win);
			egfx_host_fsm_commit(&h->fsm, &plan);
			return true;
		}

		NSWindow *win = egfx_macos_find_window(
			rt.lookup_window_id, rt.lookup_title,
			rt.lookup_outer_left, rt.lookup_outer_top,
			rt.lookup_content_w, rt.lookup_content_h,
			rt.lookup_is_child);
		if (!win || !win.contentView) {
			if (!h->native_container)
				egfx_macos_update_timer(h, false, cfg->pacing, cfg->max_fps);
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			if (h->native_container)
				egfx_macos_set_clip_tracking_suspended(clip_view, YES);
			if (!clip_view.isHidden) {
				if (h->native_container)
					egfx_macos_abort_native_tooltips();
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				clip_view.hidden = YES;
				[CATransaction commit];
			}
			return false;
		}

		NSView *cv = win.contentView;
		CGFloat scale = win.backingScaleFactor > 0.0 ? win.backingScaleFactor : 1.0;
		egfx_host_fsm_evaluate(
			&h->fsm, cfg, rt.offset_x, rt.offset_y,
			(uintptr_t) (__bridge void *) win,
			(double) scale, (double) scale, &plan);

		double w = plan.w, hh = plan.h;
		double vx1 = plan.vx1, vy1 = plan.vy1, vw = plan.vw, vh = plan.vh;
		CGFloat cv_h = cv.bounds.size.height;
		CGFloat clip_ay = [cv isFlipped]
			? (CGFloat) vy1
			: (cv_h - (CGFloat) vy1 - (CGFloat) vh);
		double rel_x = plan.rel_x;
		double rel_y = vh - (plan.y - vy1) - hh;

		bool win_changed = ((plan.dirty & EGFX_HDIRTY_PARENT) != 0)
			|| (h->attached_win != (__bridge CFTypeRef) win)
			|| (clip_view.superview != cv);
		bool z_changed = win_changed || ((plan.dirty & EGFX_HDIRTY_Z) != 0);
		bool ay_changed = !h->has_rect || fabs(h->last_cy - (double) clip_ay) > 0.25;
		bool pos_changed = ((plan.dirty & (EGFX_HDIRTY_POS | EGFX_HDIRTY_CLIP)) != 0)
			|| ay_changed;
		bool size_changed = ((plan.dirty & EGFX_HDIRTY_SIZE) != 0);
		bool style_changed = ((plan.dirty & EGFX_HDIRTY_STYLE) != 0);
		bool holes_changed = ((plan.dirty & EGFX_HDIRTY_HOLES) != 0);
		bool hit_inset_changed = fabs(h->last_right_hit_inset - cfg->right_hit_inset) > 0.1;
		h->last_right_hit_inset = cfg->right_hit_inset;
		bool vis_changed = ((plan.dirty & EGFX_HDIRTY_VISIBILITY) != 0)
			|| !prev_vis || clip_view.isHidden;
		bool needs_redraw = win_changed || size_changed || style_changed || vis_changed;

		atomic_store_explicit(&h->visible, 1, memory_order_release);

		if (needs_redraw || pos_changed || z_changed || holes_changed || hit_inset_changed) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			NSWindow *prev_attached = (win_changed && clip_view.window && clip_view.window != win)
				? clip_view.window : nil;
			if (win_changed) {
				if (clip_view.superview) {
					if (h->native_container)
						egfx_macos_set_clip_tracking_suspended(clip_view, YES);
					[clip_view removeFromSuperview];
				}
				[cv addSubview:clip_view positioned:NSWindowAbove relativeTo:nil];
				h->attached_win = (__bridge CFTypeRef) win;
			}
			if (z_changed || size_changed || vis_changed) {
				clip_view.zOrder = cfg->z_index;
				egfx_macos_sort_z_order(cv);
				h->last_z = cfg->z_index;
			}
			clip_view.frame = NSMakeRect((CGFloat) vx1, clip_ay, (CGFloat) vw, (CGFloat) vh);
			clip_view.alphaValue = (CGFloat) fmax(0.0, fmin(1.0, cfg->opacity));
			bool is_opaque = !cfg->transparent
				&& cfg->opacity >= 0.999
				&& cfg->corner_radius <= 0.25
				&& cfg->hole_count <= 0;
			bool need_clip = !h->native_container
				|| cfg->corner_radius > 0.25
				|| cfg->hole_count > 0
				|| fabs(vw - w) > 0.5
				|| fabs(vh - hh) > 0.5;
			if (@available(macOS 14.0, *)) {
				BOOL want_clips = need_clip ? YES : NO;
				if (clip_view.clipsToBounds != want_clips)
					clip_view.clipsToBounds = want_clips;
			}
			if (clip_view.layer) {
				clip_view.layer.masksToBounds = need_clip ? YES : NO;
				clip_view.layer.cornerRadius = (CGFloat) fmax(0.0, cfg->corner_radius);
				clip_view.layer.opaque = is_opaque ? YES : NO;
			}
			if (view) {
				view.frame = NSMakeRect((CGFloat) rel_x, (CGFloat) rel_y, (CGFloat) w, (CGFloat) hh);
				if (size_changed || win_changed || vis_changed)
					[view updateTrackingAreas];
			}
			if (ml && (win_changed || size_changed || style_changed)) {
				ml.contentsScale = scale;
				ml.opaque = !cfg->transparent;
				ml.drawableSize = CGSizeMake(
					(CGFloat) plan.phys_w,
					(CGFloat) plan.phys_h);
				CGColorSpaceRef srgb = egfx_macos_srgb_colorspace();
				if (srgb)
					ml.colorspace = srgb;
			}
			if (holes_changed || pos_changed || size_changed) {
				h->last_hole_count = cfg->hole_count;
				if (cfg->hole_count > 0)
					memcpy(h->last_holes, cfg->holes,
					       (size_t) cfg->hole_count * sizeof(egfx_rect_t));
				egfx_macos_apply_hole_mask(clip_view, vw, vh, cfg->holes, cfg->hole_count);
			}
			if (clip_view.isHidden)
				clip_view.hidden = NO;

			h->last_x = rel_x; h->last_y = rel_y;
			h->last_w = w;     h->last_h = hh;
			h->last_scale = scale;
			h->last_cx = vx1;  h->last_cy = clip_ay;
			h->last_cw = vw;   h->last_ch = vh;
			h->last_transparent = cfg->transparent;
			h->last_opacity = cfg->opacity;
			h->last_corner = cfg->corner_radius;
			memcpy(h->last_bg_rgba, cfg->bg_rgba, sizeof h->last_bg_rgba);
			h->has_rect = true;

			bool container_clip_resized = h->native_container
				&& (pos_changed || size_changed || win_changed || vis_changed);
			if (h->surf && (size_changed || container_clip_resized)) {
				int pw = h->native_container ? plan.phys_vw : plan.phys_w;
				int ph = h->native_container ? plan.phys_vh : plan.phys_h;
				egfx_mutex_lock(&h->surf->mu);
				h->surf->phys_w = pw;
				h->surf->phys_h = ph;
				h->surf->scale = (double) scale;
				egfx_mutex_unlock(&h->surf->mu);
				egfx_core_resize_surface(h->surf, pw, ph, (double) scale);
			}

			/* Present newly shown or resized built-in Metal surfaces synchronously
			   inside the same CATransaction as view/layer/window geometry so modal
			   popups, backdrop scrims, minibuffer, and split resizes commit on the
			   exact same VSync with zero intermediate or desynchronized frames. */
			bool sync_tx_present = !h->native_container
				&& ml != nil
				&& (size_changed || vis_changed || win_changed)
				&& needs_redraw
				&& (!h->surf || !h->surf->vtable || !h->surf->vtable->name
				    || (strcmp(h->surf->vtable->name, "egfx-2d") == 0
				        || strcmp(h->surf->vtable->name, "pixels") == 0));
			if (sync_tx_present) {
				ml.presentsWithTransaction = YES;
				atomic_store_explicit(&h->busy_retries, 0, memory_order_release);
				egfx_macos_present_visible(h);
			}
			[CATransaction commit];
			if (sync_tx_present) {
				if (g_sync_batch_depth > 0) {
					if (!g_sync_batch_tx_layers)
						g_sync_batch_tx_layers = [[NSMutableArray alloc] init];
					if (![g_sync_batch_tx_layers containsObject:ml])
						[g_sync_batch_tx_layers addObject:ml];
				} else {
					egfx_macos_schedule_tx_layers_reset(@[ml]);
				}
			}

			if (win_changed || z_changed || pos_changed || size_changed || holes_changed || hit_inset_changed || vis_changed || ptr_changed) {
				if (prev_attached)
					egfx_macos_invalidate_emacs_cursor_rects(prev_attached);
				egfx_macos_invalidate_emacs_cursor_rects(win);
			}

			if (!h->native_container && needs_redraw && !sync_tx_present) {
				atomic_store_explicit(&h->busy_retries, 0, memory_order_release);
				egfx_macos_present_visible(h);
			}
		} else if (ptr_changed) {
			egfx_macos_invalidate_emacs_cursor_rects(win);
		}
		if (!h->native_container) {
			if (win_changed && h->display_link_ref)
				egfx_macos_stop_timer(h);
			egfx_macos_update_timer(h, true, cfg->pacing, cfg->max_fps);
		}
		egfx_host_fsm_commit(&h->fsm, &plan);
		return true;
	}
}

static void
egfx_macos_drain_hidden (egfx_host_t *h)
{
	if (!h || !h->surf
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	@autoreleasepool {
		egfx_core_drain_hidden(h->surf);
	}
}

void
egfx_host_present_sync (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire))
		return;
	@autoreleasepool {
		CAMetalLayer *ml = (__bridge CAMetalLayer *) h->layer_ref;
		if (!ml || !h->surf)
			return;
		bool can_tx = !h->surf->vtable || !h->surf->vtable->name
			|| strcmp(h->surf->vtable->name, "egfx-2d") == 0
			|| strcmp(h->surf->vtable->name, "pixels") == 0;
		if (!can_tx) {
			egfx_host_request_redraw(h);
			return;
		}
		[CATransaction begin];
		[CATransaction setDisableActions:YES];
		ml.presentsWithTransaction = YES;
		atomic_store_explicit(&h->busy_retries, 0, memory_order_release);
		egfx_macos_present_visible(h);
		[CATransaction commit];
		if (g_sync_batch_depth > 0) {
			if (!g_sync_batch_tx_layers)
				g_sync_batch_tx_layers = [[NSMutableArray alloc] init];
			if (![g_sync_batch_tx_layers containsObject:ml])
				[g_sync_batch_tx_layers addObject:ml];
		} else {
			egfx_macos_schedule_tx_layers_reset(@[ml]);
		}
	}
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->busy_retries, 0, memory_order_release);
	if (atomic_exchange_explicit(&h->pending_redraw, 1, memory_order_acq_rel) != 0)
		return;
	egfx_surface_t *surf = h->surf;
	if (!surf) {
		atomic_store_explicit(&h->pending_redraw, 0, memory_order_release);
		return;
	}
	egfx_surface_retain(surf);
	dispatch_async(dispatch_get_main_queue(), ^{
		if (!atomic_load_explicit(&surf->destroyed, memory_order_acquire)
		    && surf->host == h
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			atomic_store_explicit(&h->pending_redraw, 0, memory_order_release);
			if (atomic_load_explicit(&h->visible, memory_order_acquire)) {
				if (egfx_core_needs_redraw(surf))
					egfx_macos_present_visible(h);
			} else {
				egfx_macos_drain_hidden(h);
			}
		}
		egfx_surface_release(surf);
	});
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	h->cursor_kind = cursor_kind;
	@autoreleasepool {
		if (!atomic_load_explicit(&h->visible, memory_order_acquire)
		    || h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
			return;
		EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
		if (!clip_view || !clip_view.window)
			return;
		NSPoint win_loc = clip_view.window.mouseLocationOutsideOfEventStream;
		if (egfx_macos_top_active_clip(clip_view.window, win_loc) == clip_view) {
			NSCursor *cur = egfx_macos_cursor_for_kind(cursor_kind);
			if (cur)
				[cur set];
		}
	}
}

bool
egfx_host_set_focus (egfx_host_t *h, bool focused)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	__block bool ok = false;
	void (^work)(void) = ^{
		@autoreleasepool {
			if (atomic_load_explicit(&h->destroyed, memory_order_acquire))
				return;
			NSView *view = h->native_container
				? (__bridge NSView *) h->clip_view_ref
				: (__bridge NSView *) h->host_view_ref;
			if (!view || !view.window)
				return;
			if (focused) {
				if (!atomic_load_explicit(&h->visible, memory_order_acquire))
					return;
				/* Never steal OS activation from another app when Emacs is in the
				   background, but allow focus handoff inside an active Emacs app
				   (including right after a child-frame popup closes). */
				if (![NSApp isActive])
					return;
				NSWindow *win = view.window;
				NSWindow *kw = [NSApp keyWindow];
				if (!win.isVisible || win.isMiniaturized)
					return;
				if (!win.isKeyWindow && kw != nil && kw != win)
					return;
				if (!h->native_container
				    && h->last_keyboard_mode != EGFX_KEYBOARD_RAW
				    && h->last_keyboard_mode != EGFX_KEYBOARD_IME
				    && h->last_pointer_mode != EGFX_POINTER_LOCK)
					return;
				NSView *target = view;
				if (h->native_container) {
					NSView *child = egfx_macos_find_focusable_subview(view);
					if (child)
						target = child;
					else if (view.subviews.count > 0)
						target = view.subviews.firstObject;
				}
				ok = ([win makeFirstResponder:target] != NO);
			} else {
				if (h->pointer_locked)
					egfx_macos_set_pointer_lock(h, false);
				egfx_macos_restore_emacs_focus(view);
				ok = true;
			}
		}
	};
	if ([NSThread isMainThread])
		work();
	else
		dispatch_sync(dispatch_get_main_queue(), work);
	return ok;
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if ([NSThread isMainThread]) {
		@autoreleasepool {
			return fn(ctx);
		}
	}
	__block bool ok = false;
	dispatch_sync(dispatch_get_main_queue(), ^{
		@autoreleasepool {
			ok = fn(ctx);
		}
	});
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->surf || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	@autoreleasepool {
		return egfx_core_grab_rgba(h->surf, w, h_px, dst_rgba);
	}
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	memset(out, 0, sizeof *out);
	out->platform = EGFX_PLATFORM_MACOS;
	out->handle.macos.ns_view = h->native_container
		? (void *) h->clip_view_ref
		: (void *) h->host_view_ref;
	out->handle.macos.ca_layer = (void *) h->layer_ref;
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h)
		return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	egfx_macos_set_pointer_lock(h, false);
	egfx_macos_stop_timer(h);

	@autoreleasepool {
		EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		if (clip_view)
			egfx_macos_restore_emacs_focus(clip_view);
		NSWindow *old_win = clip_view ? clip_view.window : nil;
		if (h->native_container) {
			egfx_macos_abort_native_tooltips();
			if (clip_view)
				egfx_macos_clear_subtree_tooltips(clip_view);
		}
		if (clip_view || view) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			if (clip_view && !clip_view.isHidden)
				clip_view.hidden = YES;
			if (view && !view.isHidden)
				view.hidden = YES;
			[CATransaction commit];
		}
		if (h->surf) {
			if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
				h->surf->vtable->destroy(h->surf->provider_user);
				h->surf->provider_user = NULL;
			}
			egfx_core_destroy_blitter(h->surf);
		}
		if (h->native_container && clip_view)
			egfx_macos_clear_subtree_tooltips(clip_view);

		if (view)
			view.host = NULL;
		if (clip_view)
			clip_view.host = NULL;

		if (clip_view || view) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			if (clip_view) {
				clip_view.hidden = YES;
				[clip_view removeFromSuperview];
			}
			if (view) {
				view.hidden = YES;
				[view removeFromSuperview];
			}
			[CATransaction commit];
		}
		if (old_win)
			egfx_macos_invalidate_emacs_cursor_rects(old_win);

		if (h->layer_ref)     { CFRelease(h->layer_ref);     h->layer_ref = NULL; }
		if (h->host_view_ref) { CFRelease(h->host_view_ref); h->host_view_ref = NULL; }
		if (h->clip_view_ref) { CFRelease(h->clip_view_ref); h->clip_view_ref = NULL; }
		h->attached_win = NULL;
	}
	free(h);
}

void
egfx_host_set_ime_spot (egfx_host_t *h, bool active,
                        double x, double y, double w, double h_px)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	h->ime_spot_active = active;
	if (active) {
		h->ime_spot_x = x;
		h->ime_spot_y = y;
		h->ime_spot_w = w > 1.0 ? w : 2.0;
		h->ime_spot_h = h_px > 1.0 ? h_px : 18.0;
	}
}
