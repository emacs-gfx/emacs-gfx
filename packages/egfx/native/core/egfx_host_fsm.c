/* egfx_host_fsm.c --- Platform-independent L0 Surface Host FSM  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#include "egfx_host_fsm.h"

#include <math.h>
#include <string.h>

void
egfx_host_fsm_init (egfx_host_fsm_t *fsm)
{
	if (!fsm)
		return;
	memset(fsm, 0, sizeof *fsm);
	fsm->state = EGFX_HOST_STATE_UNATTACHED;
	fsm->scale_x = 1.0;
	fsm->scale_y = 1.0;
}

void
egfx_host_fsm_invalidate_parent (egfx_host_fsm_t *fsm)
{
	if (!fsm)
		return;
	fsm->state = EGFX_HOST_STATE_UNATTACHED;
	fsm->has_committed_geom = false;
	fsm->parent_token = 0;
	fsm->dirty_on_map = EGFX_HDIRTY_VISIBILITY | EGFX_HDIRTY_PARENT
	                  | EGFX_HDIRTY_POS | EGFX_HDIRTY_SIZE | EGFX_HDIRTY_CLIP
	                  | EGFX_HDIRTY_Z | EGFX_HDIRTY_STYLE | EGFX_HDIRTY_HOLES
	                  | EGFX_HDIRTY_INPUT | EGFX_HDIRTY_PACING;
}

void
egfx_host_resolve_target (const egfx_host_target_t *target,
                          bool use_toplevel_for_embedded_child,
                          bool force_toplevel_container,
                          egfx_host_resolved_target_t *out)
{
	if (!out)
		return;
	memset(out, 0, sizeof *out);
	if (!target)
		return;

	bool redirect_to_top = target->is_child
		&& (force_toplevel_container
		    || (use_toplevel_for_embedded_child && target->embedded_in_parent));

	if (redirect_to_top) {
		out->lookup_window_id  = target->top_window_id != 0
			? target->top_window_id : target->window_id;
		out->lookup_title      = (target->top_title_hint && target->top_title_hint[0])
			? target->top_title_hint : target->title_hint;
		out->lookup_outer_left = 0.0;
		out->lookup_outer_top  = 0.0;
		out->lookup_content_w  = target->top_content_w > 0.0
			? target->top_content_w : target->content_w;
		out->lookup_content_h  = target->top_content_h > 0.0
			? target->top_content_h : target->content_h;
		out->lookup_is_child   = false;
		out->offset_x          = target->rel_x;
		out->offset_y          = target->rel_y;
	} else {
		out->lookup_window_id  = target->window_id;
		out->lookup_title      = target->title_hint;
		out->lookup_outer_left = target->outer_left;
		out->lookup_outer_top  = target->outer_top;
		out->lookup_content_w  = target->content_w;
		out->lookup_content_h  = target->content_h;
		out->lookup_is_child   = target->is_child;
		out->offset_x          = 0.0;
		out->offset_y          = 0.0;
	}
}

static void
fsm_compute_logical_box (const egfx_surface_config_t *cfg,
                         double offset_x, double offset_y,
                         double *out_x, double *out_y, double *out_w, double *out_h,
                         double *out_cx, double *out_cy, double *out_cw, double *out_ch,
                         double *out_vx1, double *out_vy1, double *out_vx2, double *out_vy2,
                         double *out_vw, double *out_vh)
{
	double x = cfg->x + offset_x;
	double y = cfg->y + offset_y;
	double w = cfg->w;
	double h = cfg->h;
	bool has_clip = (cfg->clip_w > 0.0 && cfg->clip_h > 0.0);
	double cx = has_clip ? (cfg->clip_x + offset_x) : x;
	double cy = has_clip ? (cfg->clip_y + offset_y) : y;
	double cw = has_clip ? cfg->clip_w : w;
	double ch = has_clip ? cfg->clip_h : h;

	double vx1 = fmax(x, cx);
	double vy1 = fmax(y, cy);
	double vx2 = fmin(x + w, cx + cw);
	double vy2 = fmin(y + h, cy + ch);
	double vw  = vx2 - vx1;
	double vh  = vy2 - vy1;

	*out_x = x;     *out_y = y;     *out_w = w;     *out_h = h;
	*out_cx = cx;   *out_cy = cy;   *out_cw = cw;   *out_ch = ch;
	*out_vx1 = vx1; *out_vy1 = vy1; *out_vx2 = vx2; *out_vy2 = vy2;
	*out_vw = vw;   *out_vh = vh;
}

bool
egfx_host_fsm_want_mapped (const egfx_surface_config_t *cfg,
                           double offset_x, double offset_y)
{
	if (!cfg || !cfg->visible)
		return false;
	double x, y, w, h, cx, cy, cw, ch, vx1, vy1, vx2, vy2, vw, vh;
	fsm_compute_logical_box(cfg, offset_x, offset_y,
	                        &x, &y, &w, &h, &cx, &cy, &cw, &ch,
	                        &vx1, &vy1, &vx2, &vy2, &vw, &vh);
	return w >= 1.0 && h >= 1.0 && vw >= 1.0 && vh >= 1.0;
}

egfx_surface_config_t
egfx_host_fsm_merge_config (const egfx_surface_config_t *prev_cfg,
                            const egfx_surface_config_t *incoming)
{
	egfx_surface_config_t merged;
	if (!incoming) {
		memset(&merged, 0, sizeof merged);
		if (prev_cfg)
			merged = *prev_cfg;
		return merged;
	}
	merged = *incoming;
	/* When hiding via placeholder 0x0 bounds, preserve last valid geometry on
	   `s->cfg' so `get_surface_state' and provider swaps never observe 0x0. */
	if (prev_cfg && !incoming->visible && incoming->w <= 0.0 && incoming->h <= 0.0
	    && prev_cfg->w > 0.0 && prev_cfg->h > 0.0) {
		merged.x      = prev_cfg->x;
		merged.y      = prev_cfg->y;
		merged.w      = prev_cfg->w;
		merged.h      = prev_cfg->h;
		merged.clip_x = prev_cfg->clip_x;
		merged.clip_y = prev_cfg->clip_y;
		merged.clip_w = prev_cfg->clip_w;
		merged.clip_h = prev_cfg->clip_h;
	}
	return merged;
}

static bool
fsm_holes_equal (const egfx_surface_config_t *a, const egfx_surface_config_t *b)
{
	if (a->hole_count != b->hole_count)
		return false;
	if (fabs(a->right_hit_inset - b->right_hit_inset) > 0.1)
		return false;
	for (int i = 0; i < a->hole_count && i < EGFX_MAX_HOLES; i++) {
		if (fabs(a->holes[i].x - b->holes[i].x) > 0.25
		    || fabs(a->holes[i].y - b->holes[i].y) > 0.25
		    || fabs(a->holes[i].w - b->holes[i].w) > 0.25
		    || fabs(a->holes[i].h - b->holes[i].h) > 0.25)
			return false;
	}
	return true;
}

void
egfx_host_fsm_evaluate (const egfx_host_fsm_t *fsm,
                        const egfx_surface_config_t *cfg,
                        double offset_x, double offset_y,
                        uintptr_t parent_token,
                        double scale_x, double scale_y,
                        egfx_host_plan_t *out_plan)
{
	if (!out_plan)
		return;
	memset(out_plan, 0, sizeof *out_plan);
	if (!fsm || !cfg)
		return;

	double sx = scale_x > 0.05 ? scale_x : 1.0;
	double sy = scale_y > 0.05 ? scale_y : sx;

	out_plan->prev_state = fsm->state;
	out_plan->scale_x = sx;
	out_plan->scale_y = sy;
	out_plan->cfg_snapshot = *cfg;

	fsm_compute_logical_box(
		cfg, offset_x, offset_y,
		&out_plan->x, &out_plan->y, &out_plan->w, &out_plan->h,
		&out_plan->cx, &out_plan->cy, &out_plan->cw, &out_plan->ch,
		&out_plan->vx1, &out_plan->vy1, &out_plan->vx2, &out_plan->vy2,
		&out_plan->vw, &out_plan->vh);
	out_plan->rel_x = out_plan->x - out_plan->vx1;
	out_plan->rel_y = out_plan->y - out_plan->vy1;

	bool want_mapped = cfg->visible
		&& out_plan->w >= 1.0 && out_plan->h >= 1.0
		&& out_plan->vw >= 1.0 && out_plan->vh >= 1.0;
	out_plan->want_mapped = want_mapped;

	uint32_t dirty = EGFX_HDIRTY_NONE;

	bool input_changed = !fsm->has_committed_geom
		|| fsm->cfg.pointer_mode != cfg->pointer_mode
		|| fsm->cfg.keyboard_mode != cfg->keyboard_mode
		|| fsm->cfg.gamepad_enabled != cfg->gamepad_enabled;
	if (input_changed)
		dirty |= EGFX_HDIRTY_INPUT;

	bool pacing_changed = !fsm->has_committed_geom
		|| fsm->cfg.pacing != cfg->pacing
		|| fabs(fsm->cfg.max_fps - cfg->max_fps) > 0.05;
	if (pacing_changed)
		dirty |= EGFX_HDIRTY_PACING;

	if (!want_mapped) {
		out_plan->parent_token = fsm->parent_token;
		out_plan->next_state = (fsm->state == EGFX_HOST_STATE_UNATTACHED)
			? EGFX_HOST_STATE_UNATTACHED
			: EGFX_HOST_STATE_HIDDEN;
		if (fsm->state == EGFX_HOST_STATE_MAPPED)
			dirty |= EGFX_HDIRTY_VISIBILITY;
		out_plan->dirty = dirty;
		return;
	}

	out_plan->parent_token = parent_token;
	out_plan->next_state = EGFX_HOST_STATE_MAPPED;

	out_plan->phys_x     = (int) llround(out_plan->x * sx);
	out_plan->phys_y     = (int) llround(out_plan->y * sy);
	out_plan->phys_w     = (int) llround(out_plan->w * sx);
	out_plan->phys_h     = (int) llround(out_plan->h * sy);
	if (out_plan->phys_w < 1) out_plan->phys_w = 1;
	if (out_plan->phys_h < 1) out_plan->phys_h = 1;

	out_plan->phys_vx    = (int) llround(out_plan->vx1 * sx);
	out_plan->phys_vy    = (int) llround(out_plan->vy1 * sy);
	out_plan->phys_vw    = (int) llround(out_plan->vw * sx);
	out_plan->phys_vh    = (int) llround(out_plan->vh * sy);
	if (out_plan->phys_vw < 1) out_plan->phys_vw = 1;
	if (out_plan->phys_vh < 1) out_plan->phys_vh = 1;

	out_plan->phys_rel_x = (int) llround(out_plan->rel_x * sx);
	out_plan->phys_rel_y = (int) llround(out_plan->rel_y * sy);

	if (fsm->state != EGFX_HOST_STATE_MAPPED)
		dirty |= EGFX_HDIRTY_VISIBILITY | fsm->dirty_on_map;

	if (!fsm->has_committed_geom || fsm->parent_token != parent_token)
		dirty |= EGFX_HDIRTY_PARENT | EGFX_HDIRTY_Z | EGFX_HDIRTY_POS | EGFX_HDIRTY_HOLES;

	if (!fsm->has_committed_geom
	    || fsm->phys_x != out_plan->phys_x
	    || fsm->phys_y != out_plan->phys_y
	    || fsm->phys_vx != out_plan->phys_vx
	    || fsm->phys_vy != out_plan->phys_vy
	    || fsm->phys_rel_x != out_plan->phys_rel_x
	    || fsm->phys_rel_y != out_plan->phys_rel_y
	    || fabs(fsm->vx1 - out_plan->vx1) > 0.25
	    || fabs(fsm->vy1 - out_plan->vy1) > 0.25
	    || fabs(fsm->rel_x - out_plan->rel_x) > 0.25
	    || fabs(fsm->rel_y - out_plan->rel_y) > 0.25)
		dirty |= EGFX_HDIRTY_POS;

	if (!fsm->has_committed_geom
	    || fsm->phys_w != out_plan->phys_w
	    || fsm->phys_h != out_plan->phys_h
	    || fabs(fsm->w - out_plan->w) > 0.25
	    || fabs(fsm->h - out_plan->h) > 0.25
	    || fabs(fsm->scale_x - sx) > 0.005
	    || fabs(fsm->scale_y - sy) > 0.005)
		dirty |= EGFX_HDIRTY_SIZE;

	if (!fsm->has_committed_geom
	    || fsm->phys_vw != out_plan->phys_vw
	    || fsm->phys_vh != out_plan->phys_vh
	    || fabs(fsm->vw - out_plan->vw) > 0.25
	    || fabs(fsm->vh - out_plan->vh) > 0.25)
		dirty |= EGFX_HDIRTY_CLIP;

	if (!fsm->has_committed_geom || fsm->cfg.z_index != cfg->z_index)
		dirty |= EGFX_HDIRTY_Z;

	if (!fsm->has_committed_geom
	    || fsm->cfg.transparent != cfg->transparent
	    || fabs(fsm->cfg.opacity - cfg->opacity) > 0.005
	    || fabs(fsm->cfg.corner_radius - cfg->corner_radius) > 0.25
	    || fabsf(fsm->cfg.bg_rgba[0] - cfg->bg_rgba[0]) > 0.002f
	    || fabsf(fsm->cfg.bg_rgba[1] - cfg->bg_rgba[1]) > 0.002f
	    || fabsf(fsm->cfg.bg_rgba[2] - cfg->bg_rgba[2]) > 0.002f
	    || fabsf(fsm->cfg.bg_rgba[3] - cfg->bg_rgba[3]) > 0.002f)
		dirty |= EGFX_HDIRTY_STYLE;

	if (!fsm->has_committed_geom || !fsm_holes_equal(&fsm->cfg, cfg))
		dirty |= EGFX_HDIRTY_HOLES;

	out_plan->dirty = dirty;
}

void
egfx_host_fsm_commit (egfx_host_fsm_t *fsm, const egfx_host_plan_t *plan)
{
	if (!fsm || !plan)
		return;

	fsm->state = plan->next_state;

	if (!plan->want_mapped) {
		/* Preserve last mapped geometry & parent token across HIDDEN so remapping
		   accurately diffs against the actual last-rendered dimensions! */
		fsm->cfg.visible         = false;
		fsm->cfg.pointer_mode    = plan->cfg_snapshot.pointer_mode;
		fsm->cfg.keyboard_mode   = plan->cfg_snapshot.keyboard_mode;
		fsm->cfg.gamepad_enabled = plan->cfg_snapshot.gamepad_enabled;
		fsm->cfg.pacing          = plan->cfg_snapshot.pacing;
		fsm->cfg.max_fps         = plan->cfg_snapshot.max_fps;
		if (plan->prev_state == EGFX_HOST_STATE_MAPPED)
			fsm->dirty_on_map |= (EGFX_HDIRTY_VISIBILITY | EGFX_HDIRTY_Z | EGFX_HDIRTY_HOLES);
		return;
	}

	fsm->has_committed_geom = true;
	fsm->dirty_on_map       = EGFX_HDIRTY_NONE;
	fsm->parent_token       = plan->parent_token;

	fsm->x         = plan->x;         fsm->y         = plan->y;
	fsm->w         = plan->w;         fsm->h         = plan->h;
	fsm->vx1       = plan->vx1;       fsm->vy1       = plan->vy1;
	fsm->vw        = plan->vw;        fsm->vh        = plan->vh;
	fsm->rel_x     = plan->rel_x;     fsm->rel_y     = plan->rel_y;
	fsm->scale_x   = plan->scale_x;   fsm->scale_y   = plan->scale_y;

	fsm->phys_x     = plan->phys_x;     fsm->phys_y     = plan->phys_y;
	fsm->phys_w     = plan->phys_w;     fsm->phys_h     = plan->phys_h;
	fsm->phys_vx    = plan->phys_vx;    fsm->phys_vy    = plan->phys_vy;
	fsm->phys_vw    = plan->phys_vw;    fsm->phys_vh    = plan->phys_vh;
	fsm->phys_rel_x = plan->phys_rel_x; fsm->phys_rel_y = plan->phys_rel_y;

	fsm->cfg = plan->cfg_snapshot;
	fsm->cfg.visible = true;
}

const char *
egfx_host_fsm_selftest (void)
{
	egfx_host_fsm_t fsm;
	egfx_host_plan_t plan;
	egfx_host_fsm_init(&fsm);

	/* 1. Initial unattached hide is idempotent and stays UNATTACHED. */
	egfx_surface_config_t cfg;
	memset(&cfg, 0, sizeof cfg);
	cfg.opacity = 1.0;
	cfg.max_fps = 60.0;
	egfx_host_fsm_evaluate(&fsm, &cfg, 0.0, 0.0, 0, 2.0, 2.0, &plan);
	if (plan.want_mapped || plan.next_state != EGFX_HOST_STATE_UNATTACHED)
		return "unattached hide must stay UNATTACHED";
	egfx_host_fsm_commit(&fsm, &plan);

	/* 2. Attach failure (no commit) leaves FSM UNATTACHED (rollback invariant). */
	cfg.visible = true;
	cfg.x = 10.0; cfg.y = 48.0; cfg.w = 1200.0; cfg.h = 800.0;
	egfx_host_fsm_evaluate(&fsm, &cfg, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (!plan.want_mapped || !(plan.dirty & EGFX_HDIRTY_VISIBILITY)
	    || !(plan.dirty & EGFX_HDIRTY_SIZE))
		return "initial map plan missing VISIBILITY/SIZE";
	/* Simulate OS window lookup failure -> do not commit: */
	if (fsm.state != EGFX_HOST_STATE_UNATTACHED || fsm.has_committed_geom)
		return "evaluate must not mutate FSM before commit";

	/* 3. Successful attach commits MAPPED state; second identical sync has dirty == 0. */
	egfx_host_fsm_commit(&fsm, &plan);
	if (fsm.state != EGFX_HOST_STATE_MAPPED || fsm.phys_w != 2400 || fsm.phys_h != 1600)
		return "commit did not record 2x physical size";
	egfx_host_fsm_evaluate(&fsm, &cfg, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (plan.dirty != EGFX_HDIRTY_NONE)
		return "idempotent MAPPED configure must produce dirty == 0";

	/* 4. Vertico minibuffer shrink (H=800 -> 620) -> hide with 0x0 -> remap at H=800 (`emacs-gfx#14`). */
	cfg.h = 620.0;
	egfx_host_fsm_evaluate(&fsm, &cfg, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (!(plan.dirty & (EGFX_HDIRTY_SIZE | EGFX_HDIRTY_CLIP)))
		return "minibuffer shrink must mark SIZE and CLIP dirty";
	egfx_host_fsm_commit(&fsm, &plan);

	egfx_surface_config_t hide_zero;
	memset(&hide_zero, 0, sizeof hide_zero);
	hide_zero.visible = false;
	hide_zero.max_fps = 60.0;
	egfx_surface_config_t merged = egfx_host_fsm_merge_config(&cfg, &hide_zero);
	if (merged.w != 1200.0 || merged.h != 620.0 || merged.visible)
		return "merge_config must preserve last valid geometry across 0x0 hide";
	egfx_host_fsm_evaluate(&fsm, &merged, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (plan.next_state != EGFX_HOST_STATE_HIDDEN || !(plan.dirty & EGFX_HDIRTY_VISIBILITY))
		return "MAPPED -> HIDDEN must set VISIBILITY dirty";
	egfx_host_fsm_commit(&fsm, &plan);
	if (fsm.h != 620.0 || fsm.phys_vh != 1240)
		return "HIDDEN commit must preserve last mapped height 620 (1240 phys)";

	/* Second identical hide must be a zero-dirty O(1) no-op! */
	egfx_host_fsm_evaluate(&fsm, &merged, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (plan.dirty != EGFX_HDIRTY_NONE)
		return "repeated HIDDEN configure must produce dirty == 0";

	/* Remap back at full height H=800 after minibuffer closed while hidden! */
	cfg.visible = true;
	cfg.h = 800.0;
	egfx_host_fsm_evaluate(&fsm, &cfg, 0.0, 0.0, 0x1001u, 2.0, 2.0, &plan);
	if (!(plan.dirty & EGFX_HDIRTY_VISIBILITY)
	    || !(plan.dirty & EGFX_HDIRTY_SIZE)
	    || !(plan.dirty & EGFX_HDIRTY_CLIP)
	    || !(plan.dirty & EGFX_HDIRTY_HOLES)
	    || !(plan.dirty & EGFX_HDIRTY_Z))
		return "HIDDEN -> MAPPED after hidden resize must flag VISIBILITY|SIZE|CLIP|HOLES|Z";
	egfx_host_fsm_commit(&fsm, &plan);

	/* 5. Cross-platform child-frame target resolution matrix (`emacs-gfx#15`). */
	egfx_host_target_t cf_embedded = {
		.window_id = 42, .title_hint = "Emacs Main",
		.outer_left = 242.0, .outer_top = 112.0,
		.content_w = 1440.0, .content_h = 900.0,
		.is_child = true, .embedded_in_parent = true,
		.rel_x = 242.0, .rel_y = 112.0,
		.top_window_id = 42, .top_title_hint = "Emacs Main",
		.top_content_w = 1440.0, .top_content_h = 900.0
	};
	egfx_host_resolved_target_t rt;
	/* PGTK-on-Wayland AND PGTK-on-X11 (embedded_in_parent == true): */
	egfx_host_resolve_target(&cf_embedded, true, false, &rt);
	if (rt.lookup_window_id != 42 || rt.offset_x != 242.0 || rt.offset_y != 112.0 || rt.lookup_is_child)
		return "embedded child frame on X11/Wayland must resolve to top-level + (rel_x, rel_y)";

	/* Classic X11 / macOS / Win32 child frame owning distinct native window_id = 99: */
	egfx_host_target_t cf_native = cf_embedded;
	cf_native.window_id = 99;
	cf_native.title_hint = "Child Popup";
	cf_native.content_w = 600.0;
	cf_native.content_h = 400.0;
	cf_native.embedded_in_parent = false;
	egfx_host_resolve_target(&cf_native, true, false, &rt);
	if (rt.lookup_window_id != 99 || rt.offset_x != 0.0 || rt.offset_y != 0.0 || !rt.lookup_is_child)
		return "distinct native child window must resolve to local (0, 0) inside child window";

	/* Linux GTKFixed native_container inside classic X11 child frame (`force_toplevel_container = true'): */
	egfx_host_resolve_target(&cf_native, true, true, &rt);
	if (rt.lookup_window_id != 42 || rt.offset_x != 242.0 || rt.offset_y != 112.0)
		return "toplevel container inside child frame must shift by (rel_x, rel_y) on top window";

	return NULL;
}
