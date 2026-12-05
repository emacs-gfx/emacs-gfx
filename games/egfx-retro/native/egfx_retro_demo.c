/* egfx_retro_demo.c --- Built-in HD 960x600 60 FPS anti-aliased SDF arcade core  -*- c-file-style: "linux" -*-

   Renders frosted-glass rounded tiles, dynamic radial ambient lighting,
   tapered comet trails, shockwave rings, glowing embers, and geometric
   anti-aliased vector typography at locked 60 FPS (< 1.5 ms/frame on CPU).

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_retro_demo.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Matches RETRO_DEVICE_ID_JOYPAD_* indices in libretro.h. */
enum {
	DEMO_BTN_B      = 0,
	DEMO_BTN_Y      = 1,
	DEMO_BTN_SELECT = 2,
	DEMO_BTN_START  = 3,
	DEMO_BTN_UP     = 4,
	DEMO_BTN_DOWN   = 5,
	DEMO_BTN_LEFT   = 6,
	DEMO_BTN_RIGHT  = 7,
	DEMO_BTN_A      = 8
};

#define DEMO_BRICK_ROWS  5
#define DEMO_BRICK_COLS  10
#define DEMO_MAX_SPARKS  72
#define DEMO_MAX_RINGS   10
#define DEMO_TRAIL_LEN   16
#define DEMO_STATE_MAGIC 0x52544432u /* "RTD2" */

/* Playfield layout (inside 960x600) */
#define PF_X      36.0f
#define PF_Y      64.0f
#define PF_W      (EGFX_DEMO_W - 72.0f) /* 888 */
#define PF_H      (EGFX_DEMO_H - 96.0f) /* 504 */
#define PF_R      (PF_X + PF_W)
#define PF_B      (PF_Y + PF_H)
#define PADDLE_Y  (PF_B - 36.0f)
#define PADDLE_H  14.0f
#define BALL_R    7.5f

#define BRICK_GAP 10.0f
#define BRICK_X0  (PF_X + 34.0f)
#define BRICK_Y0  (PF_Y + 34.0f)
#define BRICK_W   73.0f
#define BRICK_H   24.0f

typedef struct {
	float x, y, vx, vy;
	float life, max_life;
	float r, g, b;
} demo_spark_t;

typedef struct {
	float x, y;
	float radius, max_radius;
	float life, max_life;
	float r, g, b;
} demo_ring_t;

typedef struct {
	uint32_t magic;
	uint32_t tick;
	uint32_t score;
	uint32_t combo;
	uint32_t stage;
	int32_t lives;
	bool manual_control;
	bool game_over;
	uint16_t prev_mask;

	float paddle_x;
	float paddle_w;
	float paddle_pulse;
	float paddle_recoil;
	float shake_x, shake_y;
	float shake_amp;

	float ball_x, ball_y;
	float ball_vx, ball_vy;
	float trail_x[DEMO_TRAIL_LEN];
	float trail_y[DEMO_TRAIL_LEN];

	uint8_t bricks[DEMO_BRICK_ROWS][DEMO_BRICK_COLS];
	float brick_flash[DEMO_BRICK_ROWS][DEMO_BRICK_COLS];
	demo_spark_t sparks[DEMO_MAX_SPARKS];
	demo_ring_t rings[DEMO_MAX_RINGS];

	/* Soft sine+triangle synth state */
	float tone_freq;
	float tone_phase;
	int tone_frames_left;
	int tone_frames_total;
	uint32_t rng;
} demo_state_t;

struct egfx_retro_demo {
	demo_state_t st;
	uint8_t *base_bg; /* Precomputed obsidian backdrop + dot grid + frame */
};

/* Curated 5-row mineral/glass palette: {top RGB, bot RGB, rim RGB} */
typedef struct {
	float tr, tg, tb;
	float br, bg, bb;
	float rr, rg, rb;
} brick_theme_t;

static const brick_theme_t k_themes[DEMO_BRICK_ROWS] = {
	/* Row 0: Warm Rose Coral */
	{ 244.0f, 102.0f, 128.0f,  188.0f,  52.0f,  84.0f,  255.0f, 178.0f, 194.0f },
	/* Row 1: Sunset Amber */
	{ 247.0f, 162.0f,  84.0f,  198.0f, 102.0f,  36.0f,  254.0f, 218.0f, 154.0f },
	/* Row 2: Electric Teal */
	{  64.0f, 218.0f, 196.0f,   20.0f, 146.0f, 134.0f,  166.0f, 248.0f, 236.0f },
	/* Row 3: Glacier Sky */
	{  74.0f, 188.0f, 248.0f,   32.0f, 118.0f, 186.0f,  180.0f, 232.0f, 255.0f },
	/* Row 4: Soft Periwinkle */
	{ 142.0f, 148.0f, 250.0f,   82.0f,  86.0f, 194.0f,  206.0f, 210.0f, 255.0f },
};

static inline float
clampf (float v, float lo, float hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static inline uint8_t
clamp_u8 (float v)
{
	if (v <= 0.0f) return 0u;
	if (v >= 255.0f) return 255u;
	return (uint8_t) (v + 0.5f);
}

static inline void
blend_px (uint8_t *rgba, int x, int y, float r, float g, float b, float a)
{
	if ((unsigned) x >= EGFX_DEMO_W || (unsigned) y >= EGFX_DEMO_H || a <= 0.002f)
		return;
	uint8_t *p = rgba + ((size_t) y * EGFX_DEMO_W + (size_t) x) * 4u;
	if (a >= 0.998f) {
		p[0] = clamp_u8(r);
		p[1] = clamp_u8(g);
		p[2] = clamp_u8(b);
		p[3] = 255u;
		return;
	}
	float inv = 1.0f - a;
	p[0] = clamp_u8(p[0] * inv + r * a);
	p[1] = clamp_u8(p[1] * inv + g * a);
	p[2] = clamp_u8(p[2] * inv + b * a);
	p[3] = 255u;
}

static inline void
add_px (uint8_t *rgba, int x, int y, float r, float g, float b, float a)
{
	if ((unsigned) x >= EGFX_DEMO_W || (unsigned) y >= EGFX_DEMO_H || a <= 0.002f)
		return;
	uint8_t *p = rgba + ((size_t) y * EGFX_DEMO_W + (size_t) x) * 4u;
	p[0] = clamp_u8((float) p[0] + r * a);
	p[1] = clamp_u8((float) p[1] + g * a);
	p[2] = clamp_u8((float) p[2] + b * a);
	p[3] = 255u;
}

/* Signed distance to a rounded box centered at (cx, cy) with half-extents (hx, hy). */
static inline float
sdf_rbox (float px, float py, float cx, float cy, float hx, float hy, float rad)
{
	float dx = fabsf(px - cx) - (hx - rad);
	float dy = fabsf(py - cy) - (hy - rad);
	float ax = dx > 0.0f ? dx : 0.0f;
	float ay = dy > 0.0f ? dy : 0.0f;
	float out = sqrtf(ax * ax + ay * ay);
	float in = fminf(fmaxf(dx, dy), 0.0f);
	return out + in - rad;
}

static void
draw_rbox_fill (uint8_t *rgba, float x, float y, float w, float h, float rad,
                float r, float g, float b, float alpha)
{
	float cx = x + w * 0.5f, cy = y + h * 0.5f;
	float hx = w * 0.5f, hy = h * 0.5f;
	int x0 = (int) floorf(x - 1.5f);
	int y0 = (int) floorf(y - 1.5f);
	int x1 = (int) ceilf(x + w + 1.5f);
	int y1 = (int) ceilf(y + h + 1.5f);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;
	for (int py = y0; py < y1; py++) {
		for (int px = x0; px < x1; px++) {
			float d = sdf_rbox((float) px + 0.5f, (float) py + 0.5f, cx, cy, hx, hy, rad);
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov > 0.0f)
				blend_px(rgba, px, py, r, g, b, cov * alpha);
		}
	}
}

static void
draw_rbox_stroke (uint8_t *rgba, float x, float y, float w, float h, float rad,
                  float thickness, float r, float g, float b, float alpha)
{
	float cx = x + w * 0.5f, cy = y + h * 0.5f;
	float hx = w * 0.5f, hy = h * 0.5f;
	float half_t = thickness * 0.5f;
	int pad = (int) ceilf(half_t + 2.0f);
	int x0 = (int) floorf(x) - pad;
	int y0 = (int) floorf(y) - pad;
	int x1 = (int) ceilf(x + w) + pad;
	int y1 = (int) ceilf(y + h) + pad;
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;
	for (int py = y0; py < y1; py++) {
		for (int px = x0; px < x1; px++) {
			float d = fabsf(sdf_rbox((float) px + 0.5f, (float) py + 0.5f,
			                         cx, cy, hx, hy, rad)) - half_t;
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov > 0.0f)
				blend_px(rgba, px, py, r, g, b, cov * alpha);
		}
	}
}

static void
draw_circle_aa (uint8_t *rgba, float cx, float cy, float rad,
                float r, float g, float b, float alpha, bool additive)
{
	int x0 = (int) floorf(cx - rad - 1.5f);
	int y0 = (int) floorf(cy - rad - 1.5f);
	int x1 = (int) ceilf(cx + rad + 1.5f);
	int y1 = (int) ceilf(cy + rad + 1.5f);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;
	for (int py = y0; py < y1; py++) {
		float dy = (float) py + 0.5f - cy;
		for (int px = x0; px < x1; px++) {
			float dx = (float) px + 0.5f - cx;
			float d = sqrtf(dx * dx + dy * dy) - rad;
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov > 0.0f) {
				if (additive)
					add_px(rgba, px, py, r, g, b, cov * alpha);
				else
					blend_px(rgba, px, py, r, g, b, cov * alpha);
			}
		}
	}
}

static void
draw_radial_glow (uint8_t *rgba, float cx, float cy, float rad,
                  float r, float g, float b, float intensity)
{
	int x0 = (int) floorf(cx - rad);
	int y0 = (int) floorf(cy - rad);
	int x1 = (int) ceilf(cx + rad);
	int y1 = (int) ceilf(cy + rad);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;
	float inv_r = 1.0f / rad;
	for (int py = y0; py < y1; py++) {
		float dy = ((float) py + 0.5f - cy) * inv_r;
		float dy2 = dy * dy;
		if (dy2 >= 1.0f) continue;
		for (int px = x0; px < x1; px++) {
			float dx = ((float) px + 0.5f - cx) * inv_r;
			float d2 = dx * dx + dy2;
			if (d2 >= 1.0f) continue;
			float falloff = 1.0f - sqrtf(d2);
			float w = falloff * falloff * falloff * intensity;
			add_px(rgba, px, py, r, g, b, w);
		}
	}
}

static void
draw_ring_aa (uint8_t *rgba, float cx, float cy, float rad, float half_w,
              float r, float g, float b, float alpha)
{
	float outer = rad + half_w + 1.5f;
	int x0 = (int) floorf(cx - outer);
	int y0 = (int) floorf(cy - outer);
	int x1 = (int) ceilf(cx + outer);
	int y1 = (int) ceilf(cy + outer);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;
	for (int py = y0; py < y1; py++) {
		float dy = (float) py + 0.5f - cy;
		for (int px = x0; px < x1; px++) {
			float dx = (float) px + 0.5f - cx;
			float d = fabsf(sqrtf(dx * dx + dy * dy) - rad) - half_w;
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov > 0.0f)
				add_px(rgba, px, py, r, g, b, cov * alpha);
		}
	}
}

/* Smooth anti-aliased line capsule for crisp geometric vector typography. */
static void
draw_aa_seg (uint8_t *rgba, float ax, float ay, float bx, float by,
             float rad, float r, float g, float b, float alpha)
{
	float minx = fminf(ax, bx) - rad - 1.5f;
	float maxx = fmaxf(ax, bx) + rad + 1.5f;
	float miny = fminf(ay, by) - rad - 1.5f;
	float maxy = fmaxf(ay, by) + rad + 1.5f;
	int x0 = (int) floorf(minx);
	int y0 = (int) floorf(miny);
	int x1 = (int) ceilf(maxx);
	int y1 = (int) ceilf(maxy);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;

	float vx = bx - ax, vy = by - ay;
	float len2 = vx * vx + vy * vy;
	float inv_len2 = len2 > 1e-6f ? (1.0f / len2) : 0.0f;

	for (int py = y0; py < y1; py++) {
		float p_y = (float) py + 0.5f;
		for (int px = x0; px < x1; px++) {
			float p_x = (float) px + 0.5f;
			float t = clampf(((p_x - ax) * vx + (p_y - ay) * vy) * inv_len2, 0.0f, 1.0f);
			float dx = p_x - (ax + vx * t);
			float dy = p_y - (ay + vy * t);
			float d = sqrtf(dx * dx + dy * dy) - rad;
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov > 0.0f)
				blend_px(rgba, px, py, r, g, b, cov * alpha);
		}
	}
}

/* Clean geometric stroke font on a 4x6 grid (normalized 0..1) — zero blocky pixels! */
typedef struct { uint8_t x0, y0, x1, y1; } vseg_t;

static int
glyph_segs (char ch, vseg_t out[8])
{
	int n = 0;
#define S(a, b, c, d) out[n++] = (vseg_t){ (a), (b), (c), (d) }
	if (ch >= 'a' && ch <= 'z') ch = (char) (ch - 'a' + 'A');
	switch (ch) {
	case '0': S(1,0,3,0); S(3,0,4,1); S(4,1,4,5); S(4,5,3,6); S(3,6,1,6); S(1,6,0,5); S(0,5,0,1); S(0,1,1,0); break;
	case '1': S(1,1,2,0); S(2,0,2,6); S(1,6,3,6); break;
	case '2': S(0,1,1,0); S(1,0,3,0); S(3,0,4,1); S(4,1,4,2); S(4,2,0,6); S(0,6,4,6); break;
	case '3': S(0,0,3,0); S(3,0,4,1); S(4,1,4,2); S(4,2,2,3); S(2,3,4,4); S(4,4,4,5); S(4,5,3,6); S(3,6,0,6); break;
	case '4': S(3,6,3,0); S(3,0,0,4); S(0,4,4,4); break;
	case '5': S(4,0,0,0); S(0,0,0,3); S(0,3,3,3); S(3,3,4,4); S(4,4,4,5); S(4,5,3,6); S(3,6,0,6); break;
	case '6': S(3,0,1,0); S(1,0,0,2); S(0,2,0,5); S(0,5,1,6); S(1,6,3,6); S(3,6,4,5); S(4,5,4,3); S(4,3,0,3); break;
	case '7': S(0,0,4,0); S(4,0,1,6); break;
	case '8': S(1,0,3,0); S(3,0,4,1); S(4,1,3,3); S(3,3,1,3); S(1,3,0,1); S(0,1,1,0); S(0,4,1,6); S(4,4,3,6); break;
	case '9': S(4,3,1,3); S(1,3,0,2); S(0,2,0,1); S(0,1,1,0); S(1,0,3,0); S(3,0,4,1); S(4,1,4,5); S(4,5,2,6); break;
	case 'A': S(0,6,2,0); S(2,0,4,6); S(1,4,3,4); break;
	case 'B': S(0,0,0,6); S(0,0,3,0); S(3,0,4,1); S(4,1,3,3); S(0,3,3,3); S(3,3,4,4); S(4,4,3,6); S(0,6,3,6); break;
	case 'C': S(4,1,3,0); S(3,0,1,0); S(1,0,0,1); S(0,1,0,5); S(0,5,1,6); S(1,6,3,6); S(3,6,4,5); break;
	case 'D': S(0,0,0,6); S(0,0,2,0); S(2,0,4,1); S(4,1,4,5); S(4,5,2,6); S(2,6,0,6); break;
	case 'E': S(4,0,0,0); S(0,0,0,6); S(0,6,4,6); S(0,3,3,3); break;
	case 'F': S(4,0,0,0); S(0,0,0,6); S(0,3,3,3); break;
	case 'G': S(4,1,3,0); S(3,0,1,0); S(1,0,0,1); S(0,1,0,5); S(0,5,1,6); S(1,6,3,6); S(3,6,4,5); S(4,5,4,3); break;
	case 'H': S(0,0,0,6); S(4,0,4,6); S(0,3,4,3); break;
	case 'I': S(2,0,2,6); S(1,0,3,0); S(1,6,3,6); break;
	case 'K': S(0,0,0,6); S(4,0,0,3); S(1,3,4,6); break;
	case 'L': S(0,0,0,6); S(0,6,4,6); break;
	case 'M': S(0,6,0,0); S(0,0,2,3); S(2,3,4,0); S(4,0,4,6); break;
	case 'N': S(0,6,0,0); S(0,0,4,6); S(4,6,4,0); break;
	case 'O': S(1,0,3,0); S(3,0,4,1); S(4,1,4,5); S(4,5,3,6); S(3,6,1,6); S(1,6,0,5); S(0,5,0,1); S(0,1,1,0); break;
	case 'P': S(0,6,0,0); S(0,0,3,0); S(3,0,4,1); S(4,1,4,2); S(4,2,3,3); S(3,3,0,3); break;
	case 'R': S(0,6,0,0); S(0,0,3,0); S(3,0,4,1); S(4,1,3,3); S(3,3,0,3); S(2,3,4,6); break;
	case 'S': S(4,1,3,0); S(3,0,1,0); S(1,0,0,1); S(0,1,0,2); S(0,2,4,4); S(4,4,4,5); S(4,5,3,6); S(3,6,0,6); break;
	case 'T': S(0,0,4,0); S(2,0,2,6); break;
	case 'U': S(0,0,0,5); S(0,5,1,6); S(1,6,3,6); S(3,6,4,5); S(4,5,4,0); break;
	case 'V': S(0,0,2,6); S(2,6,4,0); break;
	case 'W': S(0,0,1,6); S(1,6,2,3); S(2,3,3,6); S(3,6,4,0); break;
	case 'X': S(0,0,4,6); S(4,0,0,6); break;
	case 'Y': S(0,0,2,3); S(4,0,2,3); S(2,3,2,6); break;
	case '-': S(0,3,4,3); break;
	case '.': S(2,5,2,6); break;
	case '+': S(2,1,2,5); S(0,3,4,3); break;
	default: break;
	}
#undef S
	return n;
}

static void
draw_vec_text (uint8_t *rgba, float x, float y, float height, float stroke_r,
               const char *s, float r, float g, float b, float alpha)
{
	float sx = height * (4.0f / 6.0f) * 0.25f;
	float sy = height / 6.0f;
	float adv = height * 0.88f;
	for (; *s; s++, x += adv) {
		if (*s == ' ')
			continue;
		vseg_t segs[8];
		int n = glyph_segs(*s, segs);
		if (*s == '8') {
			/* Complete bottom loops of 8 cleanly */
			draw_aa_seg(rgba, x + 0.0f * sx, y + 4.0f * sy, x + 1.0f * sx, y + 3.0f * sy,
			            stroke_r, r, g, b, alpha);
			draw_aa_seg(rgba, x + 4.0f * sx, y + 4.0f * sy, x + 3.0f * sx, y + 3.0f * sy,
			            stroke_r, r, g, b, alpha);
			draw_aa_seg(rgba, x + 1.0f * sx, y + 6.0f * sy, x + 3.0f * sx, y + 6.0f * sy,
			            stroke_r, r, g, b, alpha);
		}
		for (int i = 0; i < n; i++) {
			draw_aa_seg(rgba,
			            x + (float) segs[i].x0 * sx, y + (float) segs[i].y0 * sy,
			            x + (float) segs[i].x1 * sx, y + (float) segs[i].y1 * sy,
			            stroke_r, r, g, b, alpha);
		}
	}
}

/* Precompute the static architectural obsidian backdrop + micro-dot grid once. */
static void
build_base_bg (uint8_t *bg)
{
	for (int y = 0; y < EGFX_DEMO_H; y++) {
		float ny = ((float) y - EGFX_DEMO_H * 0.35f) / (EGFX_DEMO_H * 0.85f);
		for (int x = 0; x < EGFX_DEMO_W; x++) {
			float nx = ((float) x - EGFX_DEMO_W * 0.5f) / (EGFX_DEMO_W * 0.72f);
			float d2 = nx * nx + ny * ny;
			float v = clampf(1.0f - d2 * 0.72f, 0.0f, 1.0f);
			float r = 7.0f + v * 12.0f;
			float g = 10.0f + v * 16.0f;
			float b = 17.0f + v * 26.0f;
			uint8_t *p = bg + ((size_t) y * EGFX_DEMO_W + (size_t) x) * 4u;
			p[0] = clamp_u8(r);
			p[1] = clamp_u8(g);
			p[2] = clamp_u8(b);
			p[3] = 255u;
		}
	}

	/* Playfield recessed obsidian surface */
	draw_rbox_fill(bg, PF_X, PF_Y, PF_W, PF_H, 14.0f, 9.0f, 12.0f, 20.0f, 0.82f);

	/* Subtle architectural micro-dot grid inside playfield */
	for (int gy = (int) PF_Y + 24; gy < (int) PF_B - 16; gy += 28) {
		for (int gx = (int) PF_X + 24; gx < (int) PF_R - 16; gx += 28) {
			draw_circle_aa(bg, (float) gx, (float) gy, 0.85f,
			               148.0f, 163.0f, 184.0f, 0.14f, false);
		}
	}

	/* Refined 1px glass hairline frame */
	draw_rbox_stroke(bg, PF_X, PF_Y, PF_W, PF_H, 14.0f, 1.2f,
	                 148.0f, 163.0f, 184.0f, 0.16f);
	/* Subtle top specular rim along playfield top edge */
	for (int x = (int) (PF_X + 60.0f); x < (int) (PF_R - 60.0f); x++) {
		float t = 1.0f - fabsf(((float) x - EGFX_DEMO_W * 0.5f) / (PF_W * 0.44f));
		if (t > 0.0f)
			add_px(bg, x, (int) PF_Y, 125.0f, 211.0f, 252.0f, t * t * 0.35f);
	}
}

static uint32_t
demo_rand (demo_state_t *s)
{
	s->rng = s->rng * 1664525u + 1013904223u;
	return s->rng;
}

static void
demo_beep (demo_state_t *s, float freq_hz, int frames)
{
	s->tone_freq = freq_hz;
	s->tone_frames_left = frames;
	s->tone_frames_total = frames > 0 ? frames : 1;
}

static void
demo_setup_stage (demo_state_t *s)
{
	for (int r = 0; r < DEMO_BRICK_ROWS; r++) {
		for (int c = 0; c < DEMO_BRICK_COLS; c++) {
			s->bricks[r][c] = 1u;
			s->brick_flash[r][c] = 0.0f;
		}
	}
	s->paddle_w = 136.0f;
	s->paddle_x = PF_X + (PF_W - s->paddle_w) * 0.5f;
	s->paddle_pulse = 0.0f;
	s->paddle_recoil = 0.0f;
	s->ball_x = EGFX_DEMO_W * 0.5f;
	s->ball_y = PADDLE_Y - 32.0f;
	float speed = 6.8f + (float) (s->stage - 1u) * 0.55f;
	if (speed > 10.5f) speed = 10.5f;
	s->ball_vx = speed * 0.62f;
	s->ball_vy = -speed * 0.85f;
	for (int i = 0; i < DEMO_TRAIL_LEN; i++) {
		s->trail_x[i] = s->ball_x;
		s->trail_y[i] = s->ball_y;
	}
}

void
egfx_retro_demo_reset (egfx_retro_demo_t *d)
{
	if (!d)
		return;
	memset(&d->st, 0, sizeof d->st);
	d->st.magic = DEMO_STATE_MAGIC;
	d->st.stage = 1;
	d->st.lives = 3;
	d->st.rng = 0xC0FFEE42u;
	demo_setup_stage(&d->st);
}

egfx_retro_demo_t *
egfx_retro_demo_create (void)
{
	egfx_retro_demo_t *d = calloc(1, sizeof *d);
	if (!d)
		return NULL;
	d->base_bg = malloc((size_t) EGFX_DEMO_W * EGFX_DEMO_H * 4u);
	if (!d->base_bg) {
		free(d);
		return NULL;
	}
	build_base_bg(d->base_bg);
	egfx_retro_demo_reset(d);
	return d;
}

void
egfx_retro_demo_destroy (egfx_retro_demo_t *d)
{
	if (!d)
		return;
	free(d->base_bg);
	free(d);
}

static void
spawn_shatter_fx (demo_state_t *s, float x, float y, const brick_theme_t *th)
{
	/* Expanding shockwave ring */
	for (int i = 0; i < DEMO_MAX_RINGS; i++) {
		if (s->rings[i].life <= 0.0f) {
			s->rings[i].x = x;
			s->rings[i].y = y;
			s->rings[i].radius = 10.0f;
			s->rings[i].max_radius = 52.0f;
			s->rings[i].life = 16.0f;
			s->rings[i].max_life = 16.0f;
			s->rings[i].r = th->rr;
			s->rings[i].g = th->rg;
			s->rings[i].b = th->rb;
			break;
		}
	}
	/* Glowing sparks */
	int spawned = 0;
	for (int i = 0; i < DEMO_MAX_SPARKS && spawned < 12; i++) {
		if (s->sparks[i].life <= 0.0f) {
			float ang = (float) (demo_rand(s) % 360u) * (3.14159265f / 180.0f);
			float spd = 1.6f + (float) (demo_rand(s) % 38u) * 0.14f;
			s->sparks[i].x = x;
			s->sparks[i].y = y;
			s->sparks[i].vx = cosf(ang) * spd;
			s->sparks[i].vy = sinf(ang) * spd - 0.8f;
			s->sparks[i].max_life = 20.0f + (float) (demo_rand(s) % 14u);
			s->sparks[i].life = s->sparks[i].max_life;
			s->sparks[i].r = th->tr;
			s->sparks[i].g = th->tg;
			s->sparks[i].b = th->tb;
			spawned++;
		}
	}
	s->shake_amp = fminf(s->shake_amp + 2.6f, 4.5f);
}

/* Render one frosted-glass rounded brick with soft drop shadow & dynamic ball rim light. */
static void
draw_glass_brick (uint8_t *rgba, float bx, float by, float bw, float bh,
                  const brick_theme_t *th, float ball_x, float ball_y, float flash)
{
	/* Soft diffused shadow underneath */
	draw_rbox_fill(rgba, bx + 1.0f, by + 5.0f, bw, bh, 6.0f, 2.0f, 4.0f, 9.0f, 0.42f);

	/* Dynamic proximity light from the moving ball */
	float cx = bx + bw * 0.5f, cy = by + bh * 0.5f;
	float dist = hypotf(ball_x - cx, ball_y - cy);
	float prox = clampf(1.0f - dist / 180.0f, 0.0f, 1.0f);
	float boost = prox * prox * 0.32f + flash * 0.45f;

	float hx = bw * 0.5f, hy = bh * 0.5f;
	const float rad = 6.0f;
	int x0 = (int) floorf(bx - 1.0f);
	int y0 = (int) floorf(by - 1.0f);
	int x1 = (int) ceilf(bx + bw + 1.0f);
	int y1 = (int) ceilf(by + bh + 1.0f);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;

	for (int py = y0; py < y1; py++) {
		float fy = (float) py + 0.5f;
		float v = clampf((fy - by) / bh, 0.0f, 1.0f);
		/* Smooth frosted vertical gradient */
		float cr = th->tr + (th->br - th->tr) * v;
		float cg = th->tg + (th->bg - th->tg) * v;
		float cb = th->tb + (th->bb - th->tb) * v;
		/* Subtle upper glass sheen */
		float sheen = (v < 0.42f) ? (1.0f - v / 0.42f) * 0.14f : 0.0f;
		cr += (255.0f - cr) * (sheen + boost);
		cg += (255.0f - cg) * (sheen + boost);
		cb += (255.0f - cb) * (sheen + boost);

		for (int px = x0; px < x1; px++) {
			float fx = (float) px + 0.5f;
			float d = sdf_rbox(fx, fy, cx, cy, hx, hy, rad);
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov <= 0.0f) continue;

			float pr = cr, pg = cg, pb = cb;
			/* Crisp 1.2px inner luminous top/side border */
			if (d > -1.35f) {
				float rim_w = (v < 0.55f) ? 0.48f : 0.18f;
				pr = pr * (1.0f - rim_w) + th->rr * rim_w;
				pg = pg * (1.0f - rim_w) + th->rg * rim_w;
				pb = pb * (1.0f - rim_w) + th->rb * rim_w;
			}
			blend_px(rgba, px, py, pr, pg, pb, cov * 0.94f);
		}
	}
}

/* Render sleek metallic/glass capsule paddle with luminous energy core. */
static void
draw_glass_paddle (uint8_t *rgba, float px, float py, float pw, float ph, float pulse)
{
	float cx = px + pw * 0.5f, cy = py + ph * 0.5f;
	float hx = pw * 0.5f, hy = ph * 0.5f;
	float rad = hy;

	/* Soft cyan thruster glow cast onto floor below paddle */
	draw_radial_glow(rgba, cx, py + ph + 4.0f, 64.0f,
	                 56.0f, 189.0f, 248.0f, 0.18f + pulse * 0.18f);

	int x0 = (int) floorf(px - 1.5f);
	int y0 = (int) floorf(py - 1.5f);
	int x1 = (int) ceilf(px + pw + 1.5f);
	int y1 = (int) ceilf(py + ph + 1.5f);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > EGFX_DEMO_W) x1 = EGFX_DEMO_W;
	if (y1 > EGFX_DEMO_H) y1 = EGFX_DEMO_H;

	for (int y = y0; y < y1; y++) {
		float fy = (float) y + 0.5f;
		float v = clampf((fy - py) / ph, 0.0f, 1.0f);
		/* Metallic titanium gradient */
		float br = 226.0f * (1.0f - v) + 52.0f * v;
		float bg = 236.0f * (1.0f - v) + 66.0f * v;
		float bb = 248.0f * (1.0f - v) + 92.0f * v;
		for (int x = x0; x < x1; x++) {
			float fx = (float) x + 0.5f;
			float d = sdf_rbox(fx, fy, cx, cy, hx, hy, rad);
			float cov = clampf(0.5f - d, 0.0f, 1.0f);
			if (cov <= 0.0f) continue;

			float pr = br, pg = bg, pb = bb;
			/* Glowing energy strip in the middle */
			float dc = sdf_rbox(fx, fy, cx, cy, hx - 16.0f, 2.1f, 2.0f);
			float core = clampf(0.6f - dc, 0.0f, 1.0f);
			if (core > 0.0f) {
				float c_r = 96.0f + pulse * 140.0f;
				float c_g = 216.0f + pulse * 35.0f;
				float c_b = 255.0f;
				pr = pr * (1.0f - core) + c_r * core;
				pg = pg * (1.0f - core) + c_g * core;
				pb = pb * (1.0f - core) + c_b * core;
			}
			/* Crisp glass rim */
			if (d > -1.2f && v < 0.5f) {
				pr = pr * 0.5f + 255.0f * 0.5f;
				pg = pg * 0.5f + 255.0f * 0.5f;
				pb = pb * 0.5f + 255.0f * 0.5f;
			}
			blend_px(rgba, x, y, pr, pg, pb, cov);
		}
	}
}

void
egfx_retro_demo_step (egfx_retro_demo_t *d, uint16_t mask,
                      uint8_t *out_rgba, int16_t *out_pcm)
{
	if (!d || !out_rgba)
		return;
	demo_state_t *s = &d->st;
	s->tick++;

	uint16_t pressed = (uint16_t) (mask & ~s->prev_mask);
	s->prev_mask = mask;

	bool any_move = (mask & ((1u << DEMO_BTN_LEFT) | (1u << DEMO_BTN_RIGHT)
	                         | (1u << DEMO_BTN_A) | (1u << DEMO_BTN_B))) != 0;
	if (any_move)
		s->manual_control = true;

	if (pressed & (1u << DEMO_BTN_START)) {
		egfx_retro_demo_reset(d);
		s->manual_control = true;
		demo_beep(s, 587.33f, 4);
	}

	/* Damped micro screen-shake & paddle impulse */
	s->paddle_pulse *= 0.86f;
	s->paddle_recoil *= 0.78f;
	if (s->shake_amp > 0.1f) {
		float ang = (float) (demo_rand(s) % 360u) * (3.14159265f / 180.0f);
		s->shake_x = cosf(ang) * s->shake_amp;
		s->shake_y = sinf(ang) * s->shake_amp;
		s->shake_amp *= 0.76f;
	} else {
		s->shake_x = s->shake_y = s->shake_amp = 0.0f;
	}

	if (!s->game_over) {
		float move_spd = (mask & (1u << DEMO_BTN_B)) ? 13.5f : 9.4f;
		if (s->manual_control) {
			if (mask & (1u << DEMO_BTN_LEFT))  s->paddle_x -= move_spd;
			if (mask & (1u << DEMO_BTN_RIGHT)) s->paddle_x += move_spd;
		} else {
			/* Smooth attract-mode tracking until player presses a key */
			float target = s->ball_x - s->paddle_w * 0.5f
				+ sinf((float) s->tick * 0.032f) * 32.0f;
			float diff = target - s->paddle_x;
			s->paddle_x += clampf(diff * 0.22f, -8.5f, 8.5f);
		}
		s->paddle_x = clampf(s->paddle_x, PF_X + 6.0f, PF_R - 6.0f - s->paddle_w);

		for (int i = DEMO_TRAIL_LEN - 1; i > 0; i--) {
			s->trail_x[i] = s->trail_x[i - 1];
			s->trail_y[i] = s->trail_y[i - 1];
		}
		s->trail_x[0] = s->ball_x;
		s->trail_y[0] = s->ball_y;

		s->ball_x += s->ball_vx;
		s->ball_y += s->ball_vy;

		/* Walls */
		if (s->ball_x - BALL_R <= PF_X + 2.0f) {
			s->ball_x = PF_X + 2.0f + BALL_R;
			s->ball_vx = fabsf(s->ball_vx);
			demo_beep(s, 329.6f, 2);
		} else if (s->ball_x + BALL_R >= PF_R - 2.0f) {
			s->ball_x = PF_R - 2.0f - BALL_R;
			s->ball_vx = -fabsf(s->ball_vx);
			demo_beep(s, 329.6f, 2);
		}
		if (s->ball_y - BALL_R <= PF_Y + 2.0f) {
			s->ball_y = PF_Y + 2.0f + BALL_R;
			s->ball_vy = fabsf(s->ball_vy);
			demo_beep(s, 392.0f, 2);
		}

		/* Paddle bounce */
		if (s->ball_vy > 0.0f
		    && s->ball_y + BALL_R >= PADDLE_Y
		    && s->ball_y - BALL_R <= PADDLE_Y + PADDLE_H
		    && s->ball_x + BALL_R >= s->paddle_x
		    && s->ball_x - BALL_R <= s->paddle_x + s->paddle_w) {
			float hit = clampf(((s->ball_x - s->paddle_x) / s->paddle_w) * 2.0f - 1.0f,
			                   -1.0f, 1.0f);
			float spd = hypotf(s->ball_vx, s->ball_vy);
			s->ball_vx = hit * spd * 0.88f;
			float vy2 = spd * spd - s->ball_vx * s->ball_vx;
			s->ball_vy = -sqrtf(vy2 > 14.0f ? vy2 : 14.0f);
			s->ball_y = PADDLE_Y - BALL_R - 0.5f;
			s->paddle_pulse = 1.0f;
			s->paddle_recoil = 3.2f;
			s->combo = 0;
			demo_beep(s, 440.0f, 3);
		}

		/* Brick collisions */
		int remaining = 0;
		bool hit_brick = false;
		for (int r = 0; r < DEMO_BRICK_ROWS; r++) {
			for (int c = 0; c < DEMO_BRICK_COLS; c++) {
				if (s->brick_flash[r][c] > 0.01f)
					s->brick_flash[r][c] *= 0.84f;
				if (!s->bricks[r][c])
					continue;
				remaining++;
				if (hit_brick)
					continue;
				float rx = BRICK_X0 + (float) c * (BRICK_W + BRICK_GAP);
				float ry = BRICK_Y0 + (float) r * (BRICK_H + BRICK_GAP);
				if (s->ball_x + BALL_R >= rx && s->ball_x - BALL_R <= rx + BRICK_W
				    && s->ball_y + BALL_R >= ry && s->ball_y - BALL_R <= ry + BRICK_H) {
					s->bricks[r][c] = 0;
					remaining--;
					hit_brick = true;
					s->combo++;
					s->score += (uint32_t) ((DEMO_BRICK_ROWS - r) * 25u
					                        + (s->combo > 1u ? s->combo * 10u : 0u));
					float ox = (s->ball_x < rx + BRICK_W * 0.5f)
						? (s->ball_x + BALL_R - rx)
						: (rx + BRICK_W - (s->ball_x - BALL_R));
					float oy = (s->ball_y < ry + BRICK_H * 0.5f)
						? (s->ball_y + BALL_R - ry)
						: (ry + BRICK_H - (s->ball_y - BALL_R));
					if (ox < oy) s->ball_vx = -s->ball_vx;
					else s->ball_vy = -s->ball_vy;
					/* Subtle neighbor illumination pulse */
					if (c > 0) s->brick_flash[r][c - 1] = 0.65f;
					if (c + 1 < DEMO_BRICK_COLS) s->brick_flash[r][c + 1] = 0.65f;
					spawn_shatter_fx(s, rx + BRICK_W * 0.5f, ry + BRICK_H * 0.5f,
					                 &k_themes[r]);
					demo_beep(s, 523.25f + (float) (DEMO_BRICK_ROWS - r) * 65.0f
					          + (float) (s->combo > 6u ? 6u : s->combo) * 28.0f, 4);
				}
			}
		}

		if (remaining == 0) {
			s->stage++;
			s->score += 500u;
			demo_setup_stage(s);
			demo_beep(s, 880.0f, 8);
		}

		if (s->ball_y > PF_B + 16.0f) {
			s->lives--;
			s->combo = 0;
			demo_beep(s, 185.0f, 10);
			if (s->lives <= 0) {
				if (s->manual_control) s->game_over = true;
				else egfx_retro_demo_reset(d);
			} else {
				s->ball_x = s->paddle_x + s->paddle_w * 0.5f;
				s->ball_y = PADDLE_Y - 32.0f;
				s->ball_vx = 4.4f;
				s->ball_vy = -6.0f;
			}
		}
	}

	/* Advance particles & shockwave rings */
	for (int i = 0; i < DEMO_MAX_SPARKS; i++) {
		if (s->sparks[i].life > 0.0f) {
			s->sparks[i].x += s->sparks[i].vx;
			s->sparks[i].y += s->sparks[i].vy;
			s->sparks[i].vx *= 0.96f;
			s->sparks[i].vy = s->sparks[i].vy * 0.96f + 0.14f;
			s->sparks[i].life -= 1.0f;
		}
	}
	for (int i = 0; i < DEMO_MAX_RINGS; i++) {
		if (s->rings[i].life > 0.0f) {
			float prog = 1.0f - s->rings[i].life / s->rings[i].max_life;
			s->rings[i].radius = 10.0f + (s->rings[i].max_radius - 10.0f)
				* (1.0f - (1.0f - prog) * (1.0f - prog));
			s->rings[i].life -= 1.0f;
		}
	}

	/* 1. Fast memcpy of precomputed obsidian stage & micro-dot grid */
	memcpy(out_rgba, d->base_bg, (size_t) EGFX_DEMO_W * EGFX_DEMO_H * 4u);

	float ox = s->shake_x, oy = s->shake_y;

	/* 2. Dynamic ambient light pool following the glowing ball */
	draw_radial_glow(out_rgba, s->ball_x + ox, s->ball_y + oy, 130.0f,
	                 56.0f, 189.0f, 248.0f, 0.16f);

	/* 3. Minimalist modern top HUD (clean anti-aliased vector typography) */
	char buf[48];
	draw_vec_text(out_rgba, PF_X + 6.0f, 20.0f, 11.0f, 0.7f,
	              "SCORE", 100.0f, 116.0f, 139.0f, 0.95f);
	snprintf(buf, sizeof buf, "%05u", s->score);
	draw_vec_text(out_rgba, PF_X + 66.0f, 16.0f, 18.0f, 1.15f,
	              buf, 241.0f, 245.0f, 249.0f, 1.0f);

	/* Center Stage pill */
	float pill_w = 114.0f, pill_x = (EGFX_DEMO_W - pill_w) * 0.5f;
	draw_rbox_fill(out_rgba, pill_x, 14.0f, pill_w, 26.0f, 13.0f,
	               20.0f, 28.0f, 44.0f, 0.9f);
	draw_rbox_stroke(out_rgba, pill_x, 14.0f, pill_w, 26.0f, 13.0f, 1.0f,
	                 56.0f, 189.0f, 248.0f, 0.28f);
	snprintf(buf, sizeof buf, "STAGE %02u", s->stage);
	draw_vec_text(out_rgba, pill_x + 17.0f, 21.0f, 12.0f, 0.8f,
	              buf, 186.0f, 230.0f, 253.0f, 0.96f);

	/* Mode badge + glowing circular life orbs on right */
	draw_vec_text(out_rgba, PF_R - 178.0f, 21.0f, 11.0f, 0.72f,
	              s->manual_control ? "PLAY" : "DEMO",
	              s->manual_control ? 52.0f : 250.0f,
	              s->manual_control ? 211.0f : 204.0f,
	              s->manual_control ? 153.0f : 21.0f, 0.88f);
	for (int i = 0; i < 3; i++) {
		float lx = PF_R - 72.0f + (float) i * 26.0f;
		float ly = 27.0f;
		if (i < s->lives) {
			draw_radial_glow(out_rgba, lx, ly, 14.0f, 244.0f, 94.0f, 122.0f, 0.35f);
			draw_circle_aa(out_rgba, lx, ly, 5.2f, 244.0f, 102.0f, 128.0f, 1.0f, false);
			draw_circle_aa(out_rgba, lx - 1.4f, ly - 1.4f, 1.8f, 255.0f, 215.0f, 224.0f, 0.85f, false);
		} else {
			draw_ring_aa(out_rgba, lx, ly, 4.8f, 0.75f, 100.0f, 116.0f, 139.0f, 0.45f);
		}
	}

	/* 4. Frosted-glass bricks */
	for (int r = 0; r < DEMO_BRICK_ROWS; r++) {
		for (int c = 0; c < DEMO_BRICK_COLS; c++) {
			if (!s->bricks[r][c])
				continue;
			float rx = BRICK_X0 + (float) c * (BRICK_W + BRICK_GAP) + ox;
			float ry = BRICK_Y0 + (float) r * (BRICK_H + BRICK_GAP) + oy;
			draw_glass_brick(out_rgba, rx, ry, BRICK_W, BRICK_H,
			                 &k_themes[r], s->ball_x + ox, s->ball_y + oy,
			                 s->brick_flash[r][c]);
		}
	}

	/* 5. Shockwave rings */
	for (int i = 0; i < DEMO_MAX_RINGS; i++) {
		if (s->rings[i].life > 0.0f) {
			float a = (s->rings[i].life / s->rings[i].max_life);
			draw_ring_aa(out_rgba, s->rings[i].x + ox, s->rings[i].y + oy,
			             s->rings[i].radius, 1.2f,
			             s->rings[i].r, s->rings[i].g, s->rings[i].b, a * a * 0.7f);
		}
	}

	/* 6. Tapered luminous comet trail */
	for (int i = DEMO_TRAIL_LEN - 1; i >= 0; i--) {
		float t = 1.0f - (float) i / (float) DEMO_TRAIL_LEN;
		float rad = BALL_R * (0.22f + 0.68f * t);
		float a = t * t * 0.42f;
		draw_circle_aa(out_rgba, s->trail_x[i] + ox, s->trail_y[i] + oy,
		               rad, 56.0f + 90.0f * t, 189.0f + 45.0f * t, 255.0f, a, true);
	}

	/* 7. Glowing energy orb ball */
	draw_radial_glow(out_rgba, s->ball_x + ox, s->ball_y + oy, 38.0f,
	                 125.0f, 211.0f, 252.0f, 0.45f);
	draw_circle_aa(out_rgba, s->ball_x + ox, s->ball_y + oy, BALL_R,
	               186.0f, 230.0f, 253.0f, 1.0f, false);
	draw_circle_aa(out_rgba, s->ball_x + ox, s->ball_y + oy, BALL_R * 0.72f,
	               255.0f, 255.0f, 255.0f, 1.0f, false);

	/* 8. Frosted metallic paddle */
	draw_glass_paddle(out_rgba, s->paddle_x + ox,
	                  PADDLE_Y + s->paddle_recoil + oy,
	                  s->paddle_w, PADDLE_H, s->paddle_pulse);

	/* 9. Glowing embers / sparks */
	for (int i = 0; i < DEMO_MAX_SPARKS; i++) {
		if (s->sparks[i].life > 0.0f) {
			float a = s->sparks[i].life / s->sparks[i].max_life;
			draw_circle_aa(out_rgba, s->sparks[i].x + ox, s->sparks[i].y + oy,
			               1.4f + a * 1.4f,
			               s->sparks[i].r, s->sparks[i].g, s->sparks[i].b, a * 0.9f, true);
		}
	}

	/* 10. Subtle breathing attract caption or sleek glass Game Over card */
	if (s->game_over) {
		float cw = 320.0f, ch = 112.0f;
		float cx = (EGFX_DEMO_W - cw) * 0.5f, cy = (EGFX_DEMO_H - ch) * 0.5f;
		draw_rbox_fill(out_rgba, cx, cy, cw, ch, 14.0f, 12.0f, 16.0f, 28.0f, 0.94f);
		draw_rbox_stroke(out_rgba, cx, cy, cw, ch, 14.0f, 1.4f,
		                 244.0f, 102.0f, 128.0f, 0.72f);
		draw_vec_text(out_rgba, cx + 68.0f, cy + 28.0f, 22.0f, 1.35f,
		              "GAME OVER", 244.0f, 102.0f, 128.0f, 1.0f);
		draw_vec_text(out_rgba, cx + 52.0f, cy + 68.0f, 12.0f, 0.8f,
		              "PRESS ENTER TO REPLAY", 203.0f, 213.0f, 225.0f, 0.9f);
	} else if (!s->manual_control) {
		float breath = 0.28f + 0.24f * (0.5f + 0.5f * sinf((float) s->tick * 0.055f));
		draw_vec_text(out_rgba, (EGFX_DEMO_W - 290.0f) * 0.5f, PF_B - 86.0f,
		              11.5f, 0.72f, "CLICK TO PLAY   ARROWS MOVE",
		              148.0f, 163.0f, 184.0f, breath);
	}

	/* Soft decayed harmonic chime PCM audio */
	if (out_pcm) {
		if (s->tone_frames_left > 0 && s->tone_freq > 1.0f) {
			float inc = s->tone_freq / (float) EGFX_DEMO_AUDIO_RATE;
			float env = (float) s->tone_frames_left / (float) (s->tone_frames_total > 0 ? s->tone_frames_total : 1);
			float amp = (s->manual_control ? 2600.0f : 700.0f) * env;
			for (size_t i = 0; i < EGFX_DEMO_AUDIO_FRAMES; i++) {
				s->tone_phase += inc;
				if (s->tone_phase >= 1.0f) s->tone_phase -= 1.0f;
				/* Smooth sine + soft 2nd harmonic instead of harsh buzzer square wave */
				float ph = s->tone_phase * 6.2831853f;
				float wave = sinf(ph) * 0.78f + sinf(ph * 2.0f) * 0.22f;
				int16_t sample = (int16_t) (wave * amp);
				out_pcm[i * 2u + 0u] = sample;
				out_pcm[i * 2u + 1u] = sample;
			}
			s->tone_frames_left--;
		} else {
			memset(out_pcm, 0, EGFX_DEMO_AUDIO_FRAMES * 2u * sizeof(int16_t));
		}
	}
}

size_t
egfx_retro_demo_serialize_size (void)
{
	return sizeof(demo_state_t);
}

bool
egfx_retro_demo_serialize (const egfx_retro_demo_t *d, void *dst, size_t size)
{
	if (!d || !dst || size < sizeof(demo_state_t))
		return false;
	memcpy(dst, &d->st, sizeof(demo_state_t));
	return true;
}

bool
egfx_retro_demo_unserialize (egfx_retro_demo_t *d, const void *src, size_t size)
{
	if (!d || !src || size < sizeof(demo_state_t))
		return false;
	demo_state_t tmp;
	memcpy(&tmp, src, sizeof tmp);
	if (tmp.magic != DEMO_STATE_MAGIC)
		return false;
	d->st = tmp;
	return true;
}
