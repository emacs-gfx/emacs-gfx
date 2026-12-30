/* egfx_host_fsm.h --- Platform-independent L0 Surface Host FSM  -*- c-file-style: "linux" -*-

   Unifies lifecycle state transitions (`UNATTACHED' / `MAPPED' / `HIDDEN'),
   clipped viewport geometry, hidden-period resize dirty latching, atomic
   commit/rollback, and child-frame ancestor coordinate resolution across
   macOS (Cocoa/Metal), Windows (Win32/D3D11/DComp), and Linux (X11/Wayland/GTK).

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#ifndef EGFX_HOST_FSM_H
#define EGFX_HOST_FSM_H

#include "egfx_internal.h"

typedef enum {
	EGFX_HOST_STATE_UNATTACHED = 0,
	EGFX_HOST_STATE_MAPPED     = 1,
	EGFX_HOST_STATE_HIDDEN     = 2
} egfx_host_lifecycle_t;

enum {
	EGFX_HDIRTY_NONE       = 0u,
	EGFX_HDIRTY_VISIBILITY = (1u << 0),
	EGFX_HDIRTY_PARENT     = (1u << 1),
	EGFX_HDIRTY_POS        = (1u << 2),
	EGFX_HDIRTY_SIZE       = (1u << 3),
	EGFX_HDIRTY_CLIP       = (1u << 4),
	EGFX_HDIRTY_Z          = (1u << 5),
	EGFX_HDIRTY_STYLE      = (1u << 6),
	EGFX_HDIRTY_HOLES      = (1u << 7),
	EGFX_HDIRTY_INPUT      = (1u << 8),
	EGFX_HDIRTY_PACING     = (1u << 9)
};

/* Resolved OS window lookup & coordinate offset for a specific host backend. */
typedef struct {
	uint64_t lookup_window_id;
	const char *lookup_title;
	double lookup_outer_left;
	double lookup_outer_top;
	double lookup_content_w;
	double lookup_content_h;
	bool lookup_is_child;
	double offset_x;
	double offset_y;
} egfx_host_resolved_target_t;

/* Canonical clipped viewport & transition plan computed prior to OS mutation. */
typedef struct {
	egfx_host_lifecycle_t prev_state;
	egfx_host_lifecycle_t next_state;
	bool want_mapped;
	uint32_t dirty;
	uintptr_t parent_token;

	/* Logical coordinates in resolved host-window inner space */
	double x, y, w, h;
	double cx, cy, cw, ch;
	double vx1, vy1, vx2, vy2, vw, vh;
	double rel_x, rel_y;
	double scale_x, scale_y;

	/* Integer physical pixel coordinates (`llround(... * scale)') */
	int phys_x, phys_y, phys_w, phys_h;
	int phys_vx, phys_vy, phys_vw, phys_vh;
	int phys_rel_x, phys_rel_y;

	egfx_surface_config_t cfg_snapshot;
} egfx_host_plan_t;

/* Persistent per-host state machine instance embedded in each OS `egfx_host'. */
typedef struct {
	egfx_host_lifecycle_t state;
	bool has_committed_geom;
	uint32_t dirty_on_map;
	uintptr_t parent_token;

	double x, y, w, h;
	double vx1, vy1, vw, vh;
	double rel_x, rel_y;
	double scale_x, scale_y;
	int phys_x, phys_y, phys_w, phys_h;
	int phys_vx, phys_vy, phys_vw, phys_vh;
	int phys_rel_x, phys_rel_y;

	egfx_surface_config_t cfg;
} egfx_host_fsm_t;

void egfx_host_fsm_init (egfx_host_fsm_t *fsm);

/* Reset attachment & cached geometry when an underlying OS parent window dies. */
void egfx_host_fsm_invalidate_parent (egfx_host_fsm_t *fsm);

/* Resolve target OS window lookup facts and local->ancestor inner offset:
   - `use_toplevel_for_embedded_child': true on backends (X11/Wayland) where a
     child frame without its own OS window-id lives inside the top-level window.
   - `force_toplevel_container': true when the backend widget hierarchy always
     attaches to the top-level window's container (Linux GTKFixed / Wayland). */
void egfx_host_resolve_target (const egfx_host_target_t *target,
                               bool use_toplevel_for_embedded_child,
                               bool force_toplevel_container,
                               egfx_host_resolved_target_t *out);

/* Fast pre-lookup check: returns true iff `cfg' yields a >= 1x1 visible viewport. */
bool egfx_host_fsm_want_mapped (const egfx_surface_config_t *cfg,
                                double offset_x, double offset_y);

/* Merge `incoming' into `prev_cfg' while preserving last valid geometry when
   an unmapped/hide update sends zeroed placeholder bounds (`w <= 0 || h <= 0'). */
egfx_surface_config_t egfx_host_fsm_merge_config (const egfx_surface_config_t *prev_cfg,
                                                  const egfx_surface_config_t *incoming);

/* Pure evaluation: computes transition `out_plan' and `dirty' mask without
   mutating `fsm'.  Call `egfx_host_fsm_commit' only after OS mutations succeed. */
void egfx_host_fsm_evaluate (const egfx_host_fsm_t *fsm,
                             const egfx_surface_config_t *cfg,
                             double offset_x, double offset_y,
                             uintptr_t parent_token,
                             double scale_x, double scale_y,
                             egfx_host_plan_t *out_plan);

/* Commit a succeeded `plan' into `fsm', preserving last mapped geometry across
   `HIDDEN' transitions and latching `dirty_on_map' flags for future remaps. */
void egfx_host_fsm_commit (egfx_host_fsm_t *fsm, const egfx_host_plan_t *plan);

/* Deterministic C self-test verifying all FSM invariants & 4-platform target
   resolution rules.  Returns NULL on pass, or static failure description. */
const char *egfx_host_fsm_selftest (void);

/* Shared multi-click streak tracker so Win32, X11, and Wayland emit exact
   double/triple-click counts on BOTH `POINTER_DOWN' and `POINTER_UP' matching
   macOS `NSEvent.clickCount'. */
typedef struct {
	uint32_t last_button;
	uint64_t last_down_ms;
	double last_x, last_y;
	uint32_t streak;
} egfx_click_tracker_t;

static inline uint32_t
egfx_click_tracker_feed (egfx_click_tracker_t *tr, uint32_t button,
                         bool is_down, double x, double y, uint64_t now_ms,
                         uint64_t max_dt_ms, double max_dist)
{
	if (!tr || button == 0u)
		return is_down ? 1u : 0u;
	if (is_down) {
		if (tr->last_button == button && tr->streak > 0u
		    && now_ms >= tr->last_down_ms
		    && (now_ms - tr->last_down_ms) <= max_dt_ms) {
			double dx = x - tr->last_x;
			double dy = y - tr->last_y;
			if ((dx < 0.0 ? -dx : dx) <= max_dist
			    && (dy < 0.0 ? -dy : dy) <= max_dist)
				tr->streak++;
			else
				tr->streak = 1u;
		} else {
			tr->streak = 1u;
		}
		tr->last_button = button;
		tr->last_down_ms = now_ms;
		tr->last_x = x;
		tr->last_y = y;
		return tr->streak;
	}
	return (tr->last_button == button && tr->streak > 0u) ? tr->streak : 1u;
}

#endif /* EGFX_HOST_FSM_H */
