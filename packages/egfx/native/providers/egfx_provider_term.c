/* egfx_provider_term.c --- Built-in L1 "egfx-term" 120 FPS GPU terminal (pure ABI v3)  -*- c-file-style: "linux" -*-
   Direct background socket streaming from `egfx-meshd', per-codepoint 2048x2048
   GPU glyph atlas, exact 1x/2x CJK monospace cell grid, geometric box-drawing,
   120 Hz sub-pixel trackpad inertial scrollback, live mouse selection,
   Cmd+Click link/path activation, and native OS IME preedit rendering.

   Strictly includes only `egfx_providers_internal.h' (`egfx_abi.h') with zero
   `core/egfx_internal.h' or `emacs-module.h' dependencies.
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "egfx_providers_internal.h"

#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  include <winsock2.h>
#  include <ws2tcpip.h>
typedef SOCKET term_sock_t;
#  define TERM_INVALID_SOCK INVALID_SOCKET
#else
#  include <arpa/inet.h>
#  include <errno.h>
#  include <netinet/in.h>
#  include <sys/socket.h>
#  include <sys/un.h>
#  include <time.h>
#  include <unistd.h>
typedef int term_sock_t;
#  define TERM_INVALID_SOCK (-1)
#endif

#define TERM_MAGIC_B64        0x4D544631u /* "1FTM" LE */
#define TERM_MAGIC_B64_V2     0x4D544632u /* "2FTM" LE */
#define TERM_MAX_SCROLLBACK   10000
#define TERM_ATLAS_SIZE       2048
#define TERM_ATLAS_CAP        4096
#define TERM_CLUSTER_CAP      2048
#define TERM_CLUSTER_MAX_LEN  32
#define TERM_PAD_X            10.0f
#define TERM_PAD_Y            8.0f

typedef struct {
	uint32_t ch;         /* Unicode scalar; 0 = trailing half of wide cell */
	uint32_t fg;         /* 0=default, 1..16=ANSI, 17..272=256, 0x01RRGGBB=TrueColor */
	uint32_t bg;         /* same encoding as fg */
	uint32_t ul_color;   /* 0=use fg, otherwise same encoding as fg (SGR 58/59) */
	uint16_t cluster_id; /* 0=single scalar ch; 1..TERM_CLUSTER_CAP = st->clusters[id-1] */
	uint8_t  width;      /* 0, 1, or 2 */
	uint8_t  flags;      /* 1=bold, 2=dim, 4=italic, 8=underline, 16=inverse */
	uint8_t  ul_style;   /* 0=none/default, 1=straight, 2=double, 3=curly, 4=dotted, 5=dashed */
	uint8_t  ext_flags;  /* 1=strikethrough (SGR 9/29) */
} term_cell_t;

typedef struct {
	term_cell_t *cells;
	int len;
	int cap;
} term_row_t;

typedef struct {
	bool used;
	uint64_t key;
	int phys_w;
	int phys_h;
	float baseline_from_top_px;
	float left_origin_px;
	float advance_px;
	float u0, v0, du, dv;
	bool is_color;
	bool is_tile;
} term_glyph_t;

typedef struct {
	float fg[4];
	float bg[4];
	float ul_rgba[4];
	uint8_t span_w;
	uint8_t eff_ul;
	uint8_t strike;
	uint8_t selected;
	uint8_t is_box_cur;
} term_col_style_t;

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	egfx_gpu_2d_t *gpu;

	egfx_pmutex_t mu;
	egfx_pmutex_t io_mu;

	/* Typography & integer physical-pixel cell grid metrics */
	char font_family[EGFX_FONT_SPEC_CAP];
	float font_size;
	int cell_phys_w;
	int cell_phys_h;
	int pad_phys_x;
	int pad_phys_y;
	float cell_w;
	float cell_h;
	float cell_ascent;
	float cell_descent;
	float cell_baseline_y;
	float last_measured_size;
	float last_measured_scale;
	char last_measured_family[EGFX_FONT_SPEC_CAP];
	int vp_phys_w;
	int vp_phys_h;
	float vp_scale;
	float override_scale;

	/* Theme colors (RGBA 0..1) */
	bool dark_p;
	float bg_rgba[4];
	float fg_rgba[4];
	float accent_rgba[4];
	float cursor_rgba[4];
	float sel_rgba[4];
	float ansi16[16][4];

	/* Terminal screen & 10,000-line styled scrollback ring */
	int rows;
	int cols;
	term_row_t *grid;
	int grid_cap;

	term_row_t sb_ring[TERM_MAX_SCROLLBACK];
	int sb_head;  /* index of oldest row when sb_count == TERM_MAX_SCROLLBACK */
	int sb_count;

	int cursor_r;
	int cursor_c;
	int cursor_style; /* 0=bar, 1=box, 2=hbar */
	int configured_cursor_style;
	uint8_t decsusr_override; /* 0=default, 1=box, 2=bar, 3=hbar */
	bool cursor_visible;
	bool alt_screen;
	bool bracketed_paste;
	bool app_cursor;
	bool focus_events;
	uint8_t mouse_mode; /* 0=off, 1=?1000, 2=?1002, 3=?1003 */
	bool mouse_sgr;
	uint8_t mouse_btn_down;
	int last_mouse_col;
	int last_mouse_row;
	bool focused;
	bool alive;

	/* Sub-pixel smooth scrollback offset (`0.0' = live bottom) */
	float scroll_px;
	double last_scroll_sec;

	/* Mouse text selection in absolute row coordinates (`0 .. sb_count + rows - 1') */
	bool has_selection;
	bool dragging_selection;
	int sel_anchor_row;
	int sel_anchor_col;
	int sel_end_row;
	int sel_end_col;

	/* Live OS IME preedit & cursor screen anchor */
	char preedit[256];
	float ime_rect[4];

	/* Dirty tracking for zero-idle GPU redraw */
	uint64_t content_gen;
	uint64_t rendered_gen;

	/* 2048x2048 GPU Glyph Atlas */
	int atlas_cx;
	int atlas_cy;
	int atlas_shelf_h;
	bool groups_uploaded;
	term_glyph_t atlas[TERM_ATLAS_CAP];

	/* Interned multi-codepoint UTF-8 grapheme cluster table (zero per-cell malloc) */
	char clusters[TERM_CLUSTER_CAP][TERM_CLUSTER_MAX_LEN];
	int cluster_next;

	/* Reusable per-frame GPU packing buffers */
	float *shape_buf;
	int shape_cap;
	float *ov_shape_buf;
	int ov_shape_cap;
	float *label_buf;
	int label_cap;
	term_col_style_t *row_styles;
	int row_styles_cap;

	/* Direct background socket worker to `egfx-meshd' */
	char sock_addr[512];
	char auth_token[128];
	char node_name[128];
	char pty_id[128];
	char last_cwd[512];
	char last_title[256];
	atomic_int stop_io;
	atomic_int io_session_epoch;
	uint64_t io_req_seq;
	term_sock_t sock_fd;
	bool io_thread_started;
#ifdef _WIN32
	HANDLE io_thread;
#else
	pthread_t io_thread;
#endif
} term_state_t;

/* -------------------------------------------------------------------------
   Color Parsing & ANSI-256 / TrueColor Decoding
   ------------------------------------------------------------------------- */

static void
term_set_rgba_hex (float dst[4], uint32_t rgb, float a)
{
	dst[0] = (float) ((rgb >> 16) & 0xFFu) / 255.0f;
	dst[1] = (float) ((rgb >> 8) & 0xFFu) / 255.0f;
	dst[2] = (float) (rgb & 0xFFu) / 255.0f;
	dst[3] = a;
}

static bool
term_parse_hex_color (const char *s, float dst[4])
{
	if (!s || s[0] != '#')
		return false;
	size_t n = strlen(s);
	if (n != 7 && n != 9)
		return false;
	uint32_t v = 0;
	for (size_t i = 1; i < n; i++) {
		char c = s[i];
		uint32_t d;
		if (c >= '0' && c <= '9') d = (uint32_t) (c - '0');
		else if (c >= 'a' && c <= 'f') d = (uint32_t) (c - 'a' + 10);
		else if (c >= 'A' && c <= 'F') d = (uint32_t) (c - 'A' + 10);
		else return false;
		v = (v << 4) | d;
	}
	if (n == 7) {
		term_set_rgba_hex(dst, v, 1.0f);
	} else {
		dst[0] = (float) ((v >> 24) & 0xFFu) / 255.0f;
		dst[1] = (float) ((v >> 16) & 0xFFu) / 255.0f;
		dst[2] = (float) ((v >> 8) & 0xFFu) / 255.0f;
		dst[3] = (float) (v & 0xFFu) / 255.0f;
	}
	return true;
}

static void
term_init_palette (term_state_t *st, bool dark_p)
{
	static const uint32_t k_dark_ansi[16] = {
		0x1D1F21, 0xE06C75, 0x98C379, 0xE5C07B,
		0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
		0x5C6370, 0xF47067, 0xB5CEA8, 0xF0D18A,
		0x79C0FF, 0xD2A8FF, 0x76E3EA, 0xF0F4F8
	};
	static const uint32_t k_light_ansi[16] = {
		0x24292F, 0xCF222E, 0x1A7F37, 0x9A6700,
		0x0969DA, 0x8250DF, 0x0C6A7D, 0x57606A,
		0x6E7781, 0xA40E26, 0x116329, 0x7D4E00,
		0x0550AE, 0x6639BA, 0x085464, 0x1F2328
	};
	st->dark_p = dark_p;
	for (int i = 0; i < 16; i++)
		term_set_rgba_hex(st->ansi16[i], dark_p ? k_dark_ansi[i] : k_light_ansi[i], 1.0f);
}

static void
term_resolve_color (const term_state_t *st, uint32_t code, const float def_rgba[4], float out[4])
{
	if (code == 0) {
		memcpy(out, def_rgba, 4 * sizeof(float));
		return;
	}
	if (code >= 1 && code <= 16) {
		memcpy(out, st->ansi16[code - 1], 4 * sizeof(float));
		return;
	}
	if (code >= 17 && code <= 272) {
		uint32_t idx = code - 17;
		if (idx < 16) {
			memcpy(out, st->ansi16[idx], 4 * sizeof(float));
		} else if (idx < 232) {
			uint32_t n = idx - 16;
			uint32_t r = (n / 36u) * 51u;
			uint32_t g = ((n % 36u) / 6u) * 51u;
			uint32_t b = (n % 6u) * 51u;
			out[0] = (float) r / 255.0f;
			out[1] = (float) g / 255.0f;
			out[2] = (float) b / 255.0f;
			out[3] = 1.0f;
		} else {
			float gray = (float) (8u + (idx - 232u) * 10u) / 255.0f;
			out[0] = gray; out[1] = gray; out[2] = gray; out[3] = 1.0f;
		}
		return;
	}
	if (code >= 0x01000000u) {
		term_set_rgba_hex(out, code & 0xFFFFFFu, 1.0f);
		return;
	}
	memcpy(out, def_rgba, 4 * sizeof(float));
}

/* -------------------------------------------------------------------------
   Row & Grid Memory Management
   ------------------------------------------------------------------------- */

static void
term_row_ensure (term_row_t *row, int cols)
{
	if (cols > row->cap) {
		int nc = row->cap ? row->cap * 2 : 128;
		while (nc < cols) nc *= 2;
		term_cell_t *nb = realloc(row->cells, (size_t) nc * sizeof *nb);
		if (!nb)
			return;
		row->cells = nb;
		row->cap = nc;
	}
	for (int i = row->len; i < cols; i++) {
		row->cells[i].ch = ' ';
		row->cells[i].fg = 0;
		row->cells[i].bg = 0;
		row->cells[i].ul_color = 0;
		row->cells[i].cluster_id = 0;
		row->cells[i].width = 1;
		row->cells[i].flags = 0;
		row->cells[i].ul_style = 0;
		row->cells[i].ext_flags = 0;
	}
	row->len = cols;
}

static void
term_row_clear (term_row_t *row, int cols)
{
	row->len = 0;
	term_row_ensure(row, cols);
}

static void
term_grid_resize_locked (term_state_t *st, int rows, int cols)
{
	if (rows < 2) rows = 2;
	if (rows > 300) rows = 300;
	if (cols < 8) cols = 8;
	if (cols > 600) cols = 600;
	if (rows > st->grid_cap) {
		int nc = st->grid_cap ? st->grid_cap * 2 : 64;
		while (nc < rows) nc *= 2;
		term_row_t *ng = realloc(st->grid, (size_t) nc * sizeof *ng);
		if (!ng)
			return;
		memset(ng + st->grid_cap, 0, (size_t) (nc - st->grid_cap) * sizeof *ng);
		st->grid = ng;
		st->grid_cap = nc;
	}
	for (int r = 0; r < rows; r++)
		term_row_ensure(&st->grid[r], cols);
	st->rows = rows;
	st->cols = cols;
	if (st->cursor_r >= rows) st->cursor_r = rows - 1;
	if (st->cursor_c >= cols) st->cursor_c = cols - 1;
}

static void
term_sb_clear_locked (term_state_t *st)
{
	for (int i = 0; i < TERM_MAX_SCROLLBACK; i++)
		st->sb_ring[i].len = 0;
	st->sb_head = 0;
	st->sb_count = 0;
}

static term_row_t *
term_sb_push_slot_locked (term_state_t *st)
{
	int slot;
	if (st->sb_count < TERM_MAX_SCROLLBACK) {
		slot = (st->sb_head + st->sb_count) % TERM_MAX_SCROLLBACK;
		st->sb_count++;
	} else {
		slot = st->sb_head;
		st->sb_head = (st->sb_head + 1) % TERM_MAX_SCROLLBACK;
	}
	st->sb_ring[slot].len = 0;
	return &st->sb_ring[slot];
}

static const term_row_t *
term_abs_row_locked (const term_state_t *st, int abs_r)
{
	int sb_n = st->alt_screen ? 0 : st->sb_count;
	if (abs_r < 0)
		return NULL;
	if (abs_r < sb_n) {
		int slot = (st->sb_head + abs_r) % TERM_MAX_SCROLLBACK;
		return &st->sb_ring[slot];
	}
	int gr = abs_r - sb_n;
	if (gr >= 0 && gr < st->rows)
		return &st->grid[gr];
	return NULL;
}

/* -------------------------------------------------------------------------
   UTF-8 Helpers & Text Extraction (Selection, Copy, Cmd+Click Links, Snapshot)
   ------------------------------------------------------------------------- */

static int
term_utf8_encode (uint32_t cp, char out[5])
{
	if (cp == 0) cp = ' ';
	if (cp < 0x80u) {
		out[0] = (char) cp;
		out[1] = '\0';
		return 1;
	}
	if (cp < 0x800u) {
		out[0] = (char) (0xC0u | (cp >> 6));
		out[1] = (char) (0x80u | (cp & 0x3Fu));
		out[2] = '\0';
		return 2;
	}
	if (cp < 0x10000u) {
		out[0] = (char) (0xE0u | (cp >> 12));
		out[1] = (char) (0x80u | ((cp >> 6) & 0x3Fu));
		out[2] = (char) (0x80u | (cp & 0x3Fu));
		out[3] = '\0';
		return 3;
	}
	out[0] = (char) (0xF0u | (cp >> 18));
	out[1] = (char) (0x80u | ((cp >> 12) & 0x3Fu));
	out[2] = (char) (0x80u | ((cp >> 6) & 0x3Fu));
	out[3] = (char) (0x80u | (cp & 0x3Fu));
	out[4] = '\0';
	return 4;
}

static void
term_norm_selection (const term_state_t *st, int *r0, int *c0, int *r1, int *c1)
{
	if (st->sel_anchor_row < st->sel_end_row
	    || (st->sel_anchor_row == st->sel_end_row && st->sel_anchor_col <= st->sel_end_col)) {
		*r0 = st->sel_anchor_row; *c0 = st->sel_anchor_col;
		*r1 = st->sel_end_row;    *c1 = st->sel_end_col;
	} else {
		*r0 = st->sel_end_row;    *c0 = st->sel_end_col;
		*r1 = st->sel_anchor_row; *c1 = st->sel_anchor_col;
	}
}

static char *
term_extract_range_locked (const term_state_t *st, int r0, int c0, int r1, int c1)
{
	int total_rows = (st->alt_screen ? 0 : st->sb_count) + st->rows;
	if (r0 < 0) r0 = 0;
	if (r1 >= total_rows) r1 = total_rows - 1;
	if (r0 > r1)
		return NULL;
	size_t cap = (size_t) (r1 - r0 + 1) * (size_t) (st->cols * 4 + 2) + 16u;
	char *out = malloc(cap);
	if (!out)
		return NULL;
	size_t pos = 0;
	for (int r = r0; r <= r1; r++) {
		const term_row_t *row = term_abs_row_locked(st, r);
		if (row && row->len > 0) {
			int cs = (r == r0) ? c0 : 0;
			int ce = (r == r1) ? c1 : (row->len - 1);
			if (cs < 0) cs = 0;
			if (ce >= row->len) ce = row->len - 1;
			size_t line_start = pos;
			size_t last_non_space = pos;
			for (int c = cs; c <= ce; c++) {
				if (row->cells[c].width == 0)
					continue;
				uint16_t cid = row->cells[c].cluster_id;
				if (cid > 0 && cid <= TERM_CLUSTER_CAP && st->clusters[cid - 1][0]) {
					const char *cs_utf8 = st->clusters[cid - 1];
					size_t clen = strlen(cs_utf8);
					while (pos + clen + 4 >= cap) {
						cap *= 2;
						char *nb = realloc(out, cap);
						if (!nb) { free(out); return NULL; }
						out = nb;
					}
					memcpy(out + pos, cs_utf8, clen);
					pos += clen;
					last_non_space = pos;
					continue;
				}
				uint32_t cp = row->cells[c].ch ? row->cells[c].ch : ' ';
				if (pos + 8 >= cap) {
					cap *= 2;
					char *nb = realloc(out, cap);
					if (!nb) { free(out); return NULL; }
					out = nb;
				}
				char u8[5];
				int n = term_utf8_encode(cp, u8);
				memcpy(out + pos, u8, (size_t) n);
				pos += (size_t) n;
				if (cp != ' ')
					last_non_space = pos;
			}
			if (last_non_space >= line_start)
				pos = last_non_space;
		}
		if (r < r1) {
			if (pos + 4 >= cap) {
				cap *= 2;
				char *nb = realloc(out, cap);
				if (!nb) { free(out); return NULL; }
				out = nb;
			}
			out[pos++] = '\n';
		}
	}
	out[pos] = '\0';
	return out;
}

static char *
term_extract_selection_locked (const term_state_t *st)
{
	if (!st->has_selection)
		return NULL;
	int r0, c0, r1, c1;
	term_norm_selection(st, &r0, &c0, &r1, &c1);
	if (r0 == r1 && c0 == c1)
		return NULL;
	return term_extract_range_locked(st, r0, c0, r1, c1);
}

static bool
term_is_token_char (uint32_t cp)
{
	if (cp <= 32 || cp == '"' || cp == '\'' || cp == '<' || cp == '>'
	    || cp == '(' || cp == ')' || cp == '[' || cp == ']'
	    || cp == '{' || cp == '}' || cp == '`' || cp == ',')
		return false;
	return true;
}

static void
term_word_bounds_locked (const term_state_t *st, int abs_r, int col, int *out_c0, int *out_c1)
{
	const term_row_t *row = term_abs_row_locked(st, abs_r);
	if (!row || row->len <= 0) {
		*out_c0 = col; *out_c1 = col;
		return;
	}
	if (col < 0) col = 0;
	if (col >= row->len) col = row->len - 1;
	if (row->cells[col].width == 0 && col > 0)
		col--;
	if (!term_is_token_char(row->cells[col].ch)) {
		*out_c0 = col; *out_c1 = col;
		return;
	}
	int c0 = col, c1 = col;
	while (c0 > 0) {
		int prev = (row->cells[c0 - 1].width == 0 && c0 >= 2) ? (c0 - 2) : (c0 - 1);
		if (!term_is_token_char(row->cells[prev].ch))
			break;
		c0 = prev;
	}
	while (c1 + 1 < row->len) {
		int next = c1 + 1;
		if (row->cells[next].width == 0) {
			c1 = next;
			continue;
		}
		if (!term_is_token_char(row->cells[next].ch))
			break;
		c1 = next;
	}
	*out_c0 = c0;
	*out_c1 = c1;
}

/* -------------------------------------------------------------------------
   Base64 & Binary Frame Decoder + Background Socket Worker (`pty.frame_b64')
   ------------------------------------------------------------------------- */

static uint32_t
term_read_u16_le (const uint8_t *p)
{
	return (uint32_t) p[0] | ((uint32_t) p[1] << 8);
}

static uint32_t
term_read_u32_le (const uint8_t *p)
{
	return (uint32_t) p[0]
	     | ((uint32_t) p[1] << 8)
	     | ((uint32_t) p[2] << 16)
	     | ((uint32_t) p[3] << 24);
}

static size_t
term_b64_encode (const uint8_t *src, size_t len, char *dst, size_t dst_cap)
{
	static const char T[65] =
		"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
	size_t need = ((len + 2u) / 3u) * 4u;
	if (need + 1u > dst_cap)
		return 0;
	size_t o = 0;
	for (size_t i = 0; i < len; i += 3u) {
		uint32_t b0 = src[i];
		uint32_t b1 = (i + 1u < len) ? src[i + 1u] : 0u;
		uint32_t b2 = (i + 2u < len) ? src[i + 2u] : 0u;
		uint32_t n = (b0 << 16) | (b1 << 8) | b2;
		dst[o++] = T[(n >> 18) & 63u];
		dst[o++] = T[(n >> 12) & 63u];
		dst[o++] = (i + 1u < len) ? T[(n >> 6) & 63u] : '=';
		dst[o++] = (i + 2u < len) ? T[n & 63u] : '=';
	}
	dst[o] = '\0';
	return o;
}

static int
term_b64_val (uint8_t c)
{
	if (c >= 'A' && c <= 'Z') return c - 'A';
	if (c >= 'a' && c <= 'z') return c - 'a' + 26;
	if (c >= '0' && c <= '9') return c - '0' + 52;
	if (c == '+') return 62;
	if (c == '/') return 63;
	return -1;
}

static uint8_t *
term_b64_decode (const char *src, size_t src_len, size_t *out_len)
{
	*out_len = 0;
	if (!src || src_len == 0)
		return NULL;
	uint8_t *out = malloc((src_len * 3u) / 4u + 8u);
	if (!out)
		return NULL;
	size_t o = 0;
	uint32_t acc = 0;
	int bits = 0;
	for (size_t i = 0; i < src_len; i++) {
		uint8_t c = (uint8_t) src[i];
		if (c == '=')
			break;
		int v = term_b64_val(c);
		if (v < 0)
			continue;
		acc = (acc << 6) | (uint32_t) v;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			out[o++] = (uint8_t) ((acc >> bits) & 0xFFu);
		}
	}
	*out_len = o;
	return out;
}

static uint16_t
term_intern_cluster_locked (term_state_t *st, const char *utf8, size_t nbytes)
{
	if (!st || !utf8 || nbytes == 0)
		return 0;
	if (nbytes >= TERM_CLUSTER_MAX_LEN)
		nbytes = TERM_CLUSTER_MAX_LEN - 1u;
	char norm[TERM_CLUSTER_MAX_LEN];
	memcpy(norm, utf8, nbytes);
	norm[nbytes] = '\0';
	/* Linear scan over active entries (typically < 32 unique clusters per terminal). */
	for (int i = 0; i < TERM_CLUSTER_CAP; i++) {
		if (!st->clusters[i][0])
			break;
		if (strcmp(st->clusters[i], norm) == 0)
			return (uint16_t) (i + 1);
	}
	int slot = st->cluster_next % TERM_CLUSTER_CAP;
	st->cluster_next = (st->cluster_next + 1) % TERM_CLUSTER_CAP;
	memcpy(st->clusters[slot], norm, nbytes + 1u);
	return (uint16_t) (slot + 1);
}

static bool
term_apply_binary_frame (term_state_t *st, const uint8_t *buf, size_t len)
{
	if (!buf || len < 18)
		return false;
	uint32_t magic = term_read_u32_le(buf);
	bool is_v2 = (magic == TERM_MAGIC_B64_V2);
	if (!is_v2 && magic != TERM_MAGIC_B64)
		return false;
	size_t cell_stride = is_v2 ? 16u : 12u;
	int rows        = (int) term_read_u16_le(buf + 4);
	int cols        = (int) term_read_u16_le(buf + 6);
	int cur_r       = (int) term_read_u16_le(buf + 8);
	int cur_c       = (int) term_read_u16_le(buf + 10);
	uint8_t flags    = buf[12];
	uint8_t mode_ext = is_v2 ? buf[13] : 0u;
	int sb_count     = (int) term_read_u16_le(buf + 14);
	int dirty_count  = (int) term_read_u16_le(buf + 16);
	size_t pos = 18;

	egfx_pmutex_lock(&st->mu);
	bool prev_alt = st->alt_screen;
	bool new_alt = (flags & 0x02u) != 0;
	st->cursor_visible   = (flags & 0x01u) != 0;
	st->alt_screen       = new_alt;
	st->bracketed_paste  = (flags & 0x10u) != 0;
	st->app_cursor       = (flags & 0x20u) != 0;
	st->focus_events     = (flags & 0x40u) != 0;
	st->decsusr_override = mode_ext & 0x07u;
	st->mouse_mode       = (mode_ext >> 3) & 0x07u;
	st->mouse_sgr        = (mode_ext & 0x40u) != 0;
	if (st->decsusr_override == 1u)      st->cursor_style = 1;
	else if (st->decsusr_override == 2u) st->cursor_style = 0;
	else if (st->decsusr_override == 3u) st->cursor_style = 2;
	else                                 st->cursor_style = st->configured_cursor_style;
	if (prev_alt != new_alt)
		st->scroll_px = 0.0f;

	if ((st->vp_phys_w <= 0 || st->vp_phys_h <= 0)
	    && (rows != st->rows || cols != st->cols)) {
		term_grid_resize_locked(st, rows, cols);
	}
	if (flags & 0x04u) {
		for (int r = 0; r < st->rows; r++)
			term_row_clear(&st->grid[r], st->cols);
	}
	if (flags & 0x08u)
		term_sb_clear_locked(st);

	term_row_t **patched_rows = NULL;
	int patched_n = 0;
	int patched_cap = is_v2 ? (sb_count + dirty_count) : 0;
	if (patched_cap > 0)
		patched_rows = malloc((size_t) patched_cap * sizeof *patched_rows);
	bool has_frame_clusters = false;

	for (int s = 0; s < sb_count; s++) {
		if (pos + 2 > len) break;
		int cn = (int) term_read_u16_le(buf + pos);
		pos += 2;
		if (pos + (size_t) cn * cell_stride > len) break;
		term_row_t *dst = term_sb_push_slot_locked(st);
		term_row_ensure(dst, cn > 0 ? cn : 1);
		dst->len = cn;
		for (int c = 0; c < cn; c++) {
			uint32_t ch = term_read_u32_le(buf + pos);
			uint32_t fg = term_read_u32_le(buf + pos + 4);
			uint32_t bm = term_read_u32_le(buf + pos + 8);
			uint32_t ext = is_v2 ? term_read_u32_le(buf + pos + 12) : 0u;
			pos += cell_stride;
			if (is_v2 && (ch & 0x80000000u)) {
				dst->cells[c].ch = ' ';
				dst->cells[c].cluster_id = (uint16_t) ((ch & 0x7FFFFFFFu) + 1u);
				has_frame_clusters = true;
			} else {
				dst->cells[c].ch = ch;
				dst->cells[c].cluster_id = 0;
			}
			dst->cells[c].fg        = fg;
			dst->cells[c].bg        = bm & 0x01FFFFFFu;
			dst->cells[c].width     = (uint8_t) ((bm >> 25) & 0x03u);
			dst->cells[c].flags     = (uint8_t) ((bm >> 27) & 0x1Fu);
			dst->cells[c].ul_color  = ext & 0x01FFFFFFu;
			dst->cells[c].ul_style  = (uint8_t) ((ext >> 25) & 0x07u);
			dst->cells[c].ext_flags = (uint8_t) ((ext >> 28) & 0x0Fu);
		}
		if (patched_rows && patched_n < patched_cap)
			patched_rows[patched_n++] = dst;
		if (st->scroll_px > 0.5f && !st->alt_screen)
			st->scroll_px += st->cell_h;
	}

	for (int d = 0; d < dirty_count; d++) {
		if (pos + 4 > len) break;
		int r_idx = (int) term_read_u16_le(buf + pos);
		int cn    = (int) term_read_u16_le(buf + pos + 2);
		pos += 4;
		if (pos + (size_t) cn * cell_stride > len) break;
		if (r_idx >= 0 && r_idx < st->rows) {
			term_row_t *dst = &st->grid[r_idx];
			term_row_clear(dst, st->cols > cn ? st->cols : cn);
			for (int c = 0; c < cn; c++) {
				uint32_t ch = term_read_u32_le(buf + pos);
				uint32_t fg = term_read_u32_le(buf + pos + 4);
				uint32_t bm = term_read_u32_le(buf + pos + 8);
				uint32_t ext = is_v2 ? term_read_u32_le(buf + pos + 12) : 0u;
				pos += cell_stride;
				if (is_v2 && (ch & 0x80000000u)) {
					dst->cells[c].ch = ' ';
					dst->cells[c].cluster_id = (uint16_t) ((ch & 0x7FFFFFFFu) + 1u);
					has_frame_clusters = true;
				} else {
					dst->cells[c].ch = ch;
					dst->cells[c].cluster_id = 0;
				}
				dst->cells[c].fg        = fg;
				dst->cells[c].bg        = bm & 0x01FFFFFFu;
				dst->cells[c].width     = (uint8_t) ((bm >> 25) & 0x03u);
				dst->cells[c].flags     = (uint8_t) ((bm >> 27) & 0x1Fu);
				dst->cells[c].ul_color  = ext & 0x01FFFFFFu;
				dst->cells[c].ul_style  = (uint8_t) ((ext >> 25) & 0x07u);
				dst->cells[c].ext_flags = (uint8_t) ((ext >> 28) & 0x0Fu);
			}
			if (patched_rows && patched_n < patched_cap)
				patched_rows[patched_n++] = dst;
		} else {
			pos += (size_t) cn * cell_stride;
		}
	}

	/* Resolve 2FTM trailing UTF-8 grapheme cluster table into interned IDs. */
	if (is_v2 && has_frame_clusters) {
		uint32_t ccount = (pos + 4 <= len) ? term_read_u32_le(buf + pos) : 0u;
		if (pos + 4 <= len)
			pos += 4;
		uint16_t *cmap = (ccount > 0 && ccount <= 65536u)
			? calloc(ccount, sizeof *cmap) : NULL;
		for (uint32_t ci = 0; ci < ccount; ci++) {
			if (pos + 2 > len) break;
			size_t blen = (size_t) term_read_u16_le(buf + pos);
			pos += 2;
			if (pos + blen > len) break;
			if (cmap)
				cmap[ci] = term_intern_cluster_locked(st, (const char *) (buf + pos), blen);
			pos += blen;
		}
		for (int ri = 0; ri < patched_n; ri++) {
			term_row_t *row = patched_rows[ri];
			for (int c = 0; c < row->len; c++) {
				if (row->cells[c].cluster_id > 0) {
					uint32_t raw_idx = (uint32_t) row->cells[c].cluster_id - 1u;
					row->cells[c].cluster_id = (cmap && raw_idx < ccount)
						? cmap[raw_idx] : 0u;
				}
			}
		}
		free(cmap);
	}
	free(patched_rows);

	st->cursor_r = (cur_r >= 0 && cur_r < st->rows) ? cur_r : 0;
	st->cursor_c = (cur_c >= 0 && cur_c < st->cols) ? cur_c : 0;
	float max_sc = (st->alt_screen || st->sb_count <= 0)
		? 0.0f : (float) st->sb_count * st->cell_h;
	if (st->scroll_px > max_sc)
		st->scroll_px = max_sc;
	st->content_gen++;
	egfx_pmutex_unlock(&st->mu);
	return true;
}

static void
term_close_sock_raw (term_sock_t fd)
{
	if (fd == TERM_INVALID_SOCK)
		return;
#ifdef _WIN32
	shutdown(fd, SD_BOTH);
	closesocket(fd);
#else
	shutdown(fd, SHUT_RDWR);
	close(fd);
#endif
}

static bool
term_sock_write_all (term_sock_t fd, const char *buf, size_t len)
{
	if (fd == TERM_INVALID_SOCK)
		return false;
	size_t sent = 0;
	while (sent < len) {
#ifdef _WIN32
		int n = send(fd, buf + sent, (int) (len - sent), 0);
#else
		ssize_t n = send(fd, buf + sent, len - sent, 0);
#endif
		if (n <= 0)
			return false;
		sent += (size_t) n;
	}
	return true;
}

static term_sock_t
term_connect_daemon_sock (const char *addr)
{
	if (!addr || !addr[0])
		return TERM_INVALID_SOCK;
#ifndef _WIN32
	if (addr[0] == '/') {
		int fd = socket(AF_UNIX, SOCK_STREAM, 0);
		if (fd < 0)
			return TERM_INVALID_SOCK;
		struct sockaddr_un su;
		memset(&su, 0, sizeof su);
		su.sun_family = AF_UNIX;
		strncpy(su.sun_path, addr, sizeof(su.sun_path) - 1);
		if (connect(fd, (struct sockaddr *) &su, sizeof su) != 0) {
			close(fd);
			return TERM_INVALID_SOCK;
		}
		return fd;
	}
#endif
	const char *colon = strrchr(addr, ':');
	if (!colon)
		return TERM_INVALID_SOCK;
	int port = atoi(colon + 1);
	if (port <= 0 || port > 65535)
		return TERM_INVALID_SOCK;
	term_sock_t fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd == TERM_INVALID_SOCK)
		return TERM_INVALID_SOCK;
	struct sockaddr_in sin;
	memset(&sin, 0, sizeof sin);
	sin.sin_family = AF_INET;
	sin.sin_port = htons((uint16_t) port);
	sin.sin_addr.s_addr = htonl(0x7f000001u);
	if (connect(fd, (struct sockaddr *) &sin, sizeof sin) != 0) {
		term_close_sock_raw(fd);
		return TERM_INVALID_SOCK;
	}
	return fd;
}

static void
term_send_pty_bytes (term_state_t *st, const uint8_t *bytes, size_t len)
{
	if (!st || !bytes || len == 0)
		return;
	size_t b64_cap = ((len + 2u) / 3u) * 4u + 16u;
	size_t line_cap = b64_cap + 384u;
	char *b64 = malloc(b64_cap);
	char *line = malloc(line_cap);
	if (!b64 || !line) {
		free(b64);
		free(line);
		return;
	}
	term_b64_encode(bytes, len, b64, b64_cap);
	egfx_pmutex_lock(&st->io_mu);
	if (st->sock_fd != TERM_INVALID_SOCK && st->pty_id[0]) {
		uint64_t req_id = 9000000ULL + (++st->io_req_seq);
		int n = snprintf(line, line_cap,
		                 "{\"jsonrpc\":\"2.0\",\"id\":%llu,\"method\":\"pty.input\","
		                 "\"params\":{\"node\":\"%s\",\"pty_id\":\"%s\",\"data_b64\":\"%s\"}}\n",
		                 (unsigned long long) req_id,
		                 st->node_name[0] ? st->node_name : "local",
		                 st->pty_id, b64);
		if (n > 0 && (size_t) n < line_cap)
			term_sock_write_all(st->sock_fd, line, (size_t) n);
	}
	egfx_pmutex_unlock(&st->io_mu);
	free(b64);
	free(line);
}

static void
term_send_pty_resize (term_state_t *st, int rows, int cols)
{
	char line[384];
	egfx_pmutex_lock(&st->io_mu);
	if (st->sock_fd != TERM_INVALID_SOCK && st->pty_id[0]) {
		uint64_t req_id = 9500000ULL + (++st->io_req_seq);
		int n = snprintf(line, sizeof line,
		                 "{\"jsonrpc\":\"2.0\",\"id\":%llu,\"method\":\"pty.resize\","
		                 "\"params\":{\"node\":\"%s\",\"pty_id\":\"%s\",\"rows\":%d,\"cols\":%d}}\n",
		                 (unsigned long long) req_id,
		                 st->node_name[0] ? st->node_name : "local",
		                 st->pty_id, rows, cols);
		if (n > 0 && (size_t) n < sizeof line)
			term_sock_write_all(st->sock_fd, line, (size_t) n);
	}
	egfx_pmutex_unlock(&st->io_mu);
}

/* Extract `"key":<u64>' or `"key":"<str>"' from flat NDJSON daemon line. */
static bool
term_json_u64 (const char *json, const char *key, uint64_t *out)
{
	const char *p = strstr(json, key);
	if (!p) return false;
	p += strlen(key);
	while (*p == ' ' || *p == ':') p++;
	if (*p < '0' || *p > '9') return false;
	*out = strtoull(p, NULL, 10);
	return true;
}

static bool
term_json_str_slice (const char *json, const char *key, const char **out_s, size_t *out_n)
{
	const char *p = strstr(json, key);
	if (!p) return false;
	p += strlen(key);
	while (*p == ' ' || *p == ':') p++;
	if (*p != '"') return false;
	p++;
	const char *start = p;
	while (*p && *p != '"') {
		if (*p == '\\' && p[1]) p += 2;
		else p++;
	}
	*out_s = start;
	*out_n = (size_t) (p - start);
	return true;
}

typedef struct {
	char *buf;
	size_t len;
	size_t cap;
} term_line_reader_t;

static char *
term_read_json_line (term_sock_t fd, term_line_reader_t *lr)
{
	for (;;) {
		for (size_t i = 0; i < lr->len; i++) {
			if (lr->buf[i] == '\n') {
				char *line = malloc(i + 1u);
				if (!line) return NULL;
				memcpy(line, lr->buf, i);
				line[i] = '\0';
				size_t rem = lr->len - (i + 1u);
				if (rem > 0)
					memmove(lr->buf, lr->buf + i + 1u, rem);
				lr->len = rem;
				return line;
			}
		}
		if (lr->len + 8192u > lr->cap) {
			size_t nc = lr->cap ? lr->cap * 2u : 32768u;
			char *nb = realloc(lr->buf, nc);
			if (!nb) return NULL;
			lr->buf = nb;
			lr->cap = nc;
		}
#ifdef _WIN32
		int n = recv(fd, lr->buf + lr->len, 8192, 0);
#else
		ssize_t n = recv(fd, lr->buf + lr->len, 8192, 0);
#endif
		if (n <= 0)
			return NULL;
		lr->len += (size_t) n;
	}
}

static void
term_sleep_interruptible (term_state_t *st, int expected_epoch, int total_ms)
{
	int rem = total_ms;
	while (rem > 0
	       && !atomic_load_explicit(&st->stop_io, memory_order_acquire)
	       && (expected_epoch < 0
	           || atomic_load_explicit(&st->io_session_epoch, memory_order_acquire) == expected_epoch)) {
		int step = rem > 25 ? 25 : rem;
#ifdef _WIN32
		Sleep((DWORD) step);
#else
		struct timespec ts = { 0, (long) step * 1000000L };
		nanosleep(&ts, NULL);
#endif
		rem -= step;
	}
}

#ifdef _WIN32
static DWORD WINAPI
term_io_worker (LPVOID arg)
#else
static void *
term_io_worker (void *arg)
#endif
{
	term_state_t *st = (term_state_t *) arg;
	term_line_reader_t lr = { NULL, 0, 0 };
	int active_epoch = -1;
	int auth_err_notified_epoch = -1;
	int conn_backoff_ms = 100;
	uint64_t since_gen = 0;
	uint64_t since_sb = 0;
	uint64_t poll_id = 10;

	while (!atomic_load_explicit(&st->stop_io, memory_order_acquire)) {
		int cur_epoch = atomic_load_explicit(&st->io_session_epoch, memory_order_acquire);
		char addr[512], tok[128], node[128], pid[128];
		int init_r, init_c;

		egfx_pmutex_lock(&st->io_mu);
		snprintf(addr, sizeof addr, "%s", st->sock_addr);
		snprintf(tok, sizeof tok, "%s", st->auth_token);
		snprintf(node, sizeof node, "%s", st->node_name[0] ? st->node_name : "local");
		snprintf(pid, sizeof pid, "%s", st->pty_id);
		egfx_pmutex_unlock(&st->io_mu);

		egfx_pmutex_lock(&st->mu);
		init_r = st->rows;
		init_c = st->cols;
		egfx_pmutex_unlock(&st->mu);

		if (!addr[0] || !pid[0]) {
			term_sleep_interruptible(st, cur_epoch, 50);
			continue;
		}

		if (cur_epoch != active_epoch) {
			active_epoch = cur_epoch;
			since_gen = 0;
			since_sb = 0;
			conn_backoff_ms = 100;
		}

		term_sock_t fd = term_connect_daemon_sock(addr);
		if (fd == TERM_INVALID_SOCK) {
			term_sleep_interruptible(st, active_epoch, conn_backoff_ms);
			conn_backoff_ms = conn_backoff_ms < 2000 ? conn_backoff_ms * 2 : 2000;
			continue;
		}

		char hello[512];
		int hn = snprintf(hello, sizeof hello,
		                  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"client.hello\","
		                  "\"params\":{\"token\":\"%s\",\"kind\":\"egfx-term\",\"label\":\"egfx-term\"}}\n",
		                  tok);
		if (hn <= 0 || !term_sock_write_all(fd, hello, (size_t) hn)) {
			term_close_sock_raw(fd);
			term_sleep_interruptible(st, active_epoch, conn_backoff_ms);
			conn_backoff_ms = conn_backoff_ms < 2000 ? conn_backoff_ms * 2 : 2000;
			continue;
		}
		lr.len = 0;
		char *hresp = term_read_json_line(fd, &lr);
		if (!hresp || strstr(hresp, "\"error\"")) {
			bool is_auth_err = (hresp && strstr(hresp, "auth") != NULL);
			free(hresp);
			term_close_sock_raw(fd);
			if (is_auth_err && auth_err_notified_epoch != active_epoch
			    && st->host && st->host->emit_event) {
				auth_err_notified_epoch = active_epoch;
				st->host->emit_event(st->surf, "term-auth-error", NULL, 0);
			}
			term_sleep_interruptible(st, active_epoch, conn_backoff_ms);
			conn_backoff_ms = conn_backoff_ms < 2000 ? conn_backoff_ms * 2 : 2000;
			continue;
		}
		free(hresp);
		conn_backoff_ms = 100;

		egfx_pmutex_lock(&st->io_mu);
		if (st->sock_fd != TERM_INVALID_SOCK)
			term_close_sock_raw(st->sock_fd);
		st->sock_fd = fd;
		egfx_pmutex_unlock(&st->io_mu);

		term_send_pty_resize(st, init_r, init_c);

		int rpc_backoff_ms = 200;
		while (!atomic_load_explicit(&st->stop_io, memory_order_acquire)
		       && atomic_load_explicit(&st->io_session_epoch, memory_order_acquire) == active_epoch) {
			char req[512];
			uint64_t my_id = ++poll_id;
			int rn = snprintf(req, sizeof req,
			                  "{\"jsonrpc\":\"2.0\",\"id\":%llu,\"method\":\"pty.frame_b64\","
			                  "\"params\":{\"node\":\"%s\",\"pty_id\":\"%s\","
			                  "\"since_gen\":%llu,\"since_sb_seq\":%llu,\"wait_ms\":250}}\n",
			                  (unsigned long long) my_id, node, pid,
			                  (unsigned long long) since_gen,
			                  (unsigned long long) since_sb);
			bool ok_w = false;
			egfx_pmutex_lock(&st->io_mu);
			if (st->sock_fd == fd && rn > 0)
				ok_w = term_sock_write_all(fd, req, (size_t) rn);
			egfx_pmutex_unlock(&st->io_mu);
			if (!ok_w)
				break;

			/* Read lines until we get our `my_id' response (skipping pipelined input acks). */
			bool got_poll_reply = false;
			bool got_rpc_error = false;
			bool pty_exited = false;
			while (!got_poll_reply && !atomic_load_explicit(&st->stop_io, memory_order_acquire)) {
				char *line = term_read_json_line(fd, &lr);
				if (!line) {
					ok_w = false;
					break;
				}
				uint64_t resp_id = 0;
				if (term_json_u64(line, "\"id\"", &resp_id) && resp_id == my_id) {
					got_poll_reply = true;
					if (strstr(line, "\"error\"") != NULL) {
						got_rpc_error = true;
						free(line);
						break;
					}
					rpc_backoff_ms = 200;
					uint64_t ng = since_gen, nsb = since_sb;
					if (term_json_u64(line, "\"gen\"", &ng))
						since_gen = ng;
					if (term_json_u64(line, "\"sb_seq\"", &nsb))
						since_sb = nsb;

					const char *b64_s = NULL;
					size_t b64_n = 0;
					bool redrawn = false;
					if (term_json_str_slice(line, "\"frame_b64\"", &b64_s, &b64_n) && b64_n > 0) {
						size_t bin_len = 0;
						uint8_t *bin = term_b64_decode(b64_s, b64_n, &bin_len);
						if (bin) {
							redrawn = term_apply_binary_frame(st, bin, bin_len);
							free(bin);
						}
					}

					/* Sync cwd / title / alive metadata changes to Emacs without polling. */
					bool alive_now = (strstr(line, "\"alive\":false") == NULL);
					if (!alive_now)
						pty_exited = true;
					const char *cwd_s = NULL, *tit_s = NULL;
					size_t cwd_n = 0, tit_n = 0;
					char new_cwd[512] = {0}, new_tit[256] = {0};
					bool meta_changed = false;
					if (term_json_str_slice(line, "\"cwd\"", &cwd_s, &cwd_n) && cwd_n > 0 && cwd_n < sizeof new_cwd) {
						memcpy(new_cwd, cwd_s, cwd_n);
						new_cwd[cwd_n] = '\0';
					}
					if (term_json_str_slice(line, "\"title\"", &tit_s, &tit_n) && tit_n < sizeof new_tit) {
						memcpy(new_tit, tit_s, tit_n);
						new_tit[tit_n] = '\0';
					}
					egfx_pmutex_lock(&st->mu);
					if (alive_now != st->alive) {
						st->alive = alive_now;
						meta_changed = true;
					}
					if (new_cwd[0] && strcmp(new_cwd, st->last_cwd) != 0) {
						snprintf(st->last_cwd, sizeof st->last_cwd, "%s", new_cwd);
						meta_changed = true;
					}
					if (strcmp(new_tit, st->last_title) != 0) {
						snprintf(st->last_title, sizeof st->last_title, "%s", new_tit);
						meta_changed = true;
					}
					char emit_cwd[512], emit_tit[256];
					snprintf(emit_cwd, sizeof emit_cwd, "%s", st->last_cwd);
					snprintf(emit_tit, sizeof emit_tit, "%s", st->last_title);
					egfx_pmutex_unlock(&st->mu);

					if (redrawn && st->host && st->host->request_redraw)
						st->host->request_redraw(st->surf);
					if (meta_changed && st->host && st->host->emit_event) {
						egfx_kv_t kvs[3];
						kvs[0].key = "cwd";
						kvs[0].value.kind = EGFX_VAL_STRING;
						kvs[0].value.owned = false;
						kvs[0].value.as.str.ptr = emit_cwd;
						kvs[0].value.as.str.len = strlen(emit_cwd);
						kvs[1].key = "title";
						kvs[1].value.kind = EGFX_VAL_STRING;
						kvs[1].value.owned = false;
						kvs[1].value.as.str.ptr = emit_tit;
						kvs[1].value.as.str.len = strlen(emit_tit);
						kvs[2].key = "alive";
						kvs[2].value.kind = EGFX_VAL_BOOL;
						kvs[2].value.owned = false;
						kvs[2].value.as.b = alive_now;
						st->host->emit_event(st->surf, "term-meta", kvs, 3);
					}
				}
				free(line);
			}
			if (!ok_w)
				break;
			if (got_rpc_error) {
				term_sleep_interruptible(st, active_epoch, rpc_backoff_ms);
				rpc_backoff_ms = rpc_backoff_ms < 2000 ? rpc_backoff_ms * 2 : 2000;
			} else if (pty_exited) {
				term_sleep_interruptible(st, active_epoch, 1000);
			}
		}

		egfx_pmutex_lock(&st->io_mu);
		if (st->sock_fd == fd)
			st->sock_fd = TERM_INVALID_SOCK;
		egfx_pmutex_unlock(&st->io_mu);
		term_close_sock_raw(fd);
		if (!atomic_load_explicit(&st->stop_io, memory_order_acquire)
		    && atomic_load_explicit(&st->io_session_epoch, memory_order_acquire) == active_epoch) {
			term_sleep_interruptible(st, active_epoch, conn_backoff_ms);
			conn_backoff_ms = conn_backoff_ms < 2000 ? conn_backoff_ms * 2 : 2000;
		}
	}

	free(lr.buf);
#ifdef _WIN32
	return 0;
#else
	return NULL;
#endif
}

/* -------------------------------------------------------------------------
   120 FPS Physical-Grid GPU Atlas, 3-Channel Glyph Pipeline & Run Renderer
   ------------------------------------------------------------------------- */

#define TERM_KEY_TAG_TEXT      0ULL
#define TERM_KEY_TAG_PROC_TILE 0x54494C4500000000ULL
#define TERM_KEY_TAG_FONT_TILE 0x4654494C00000000ULL

static void
term_atlas_clear (term_state_t *st)
{
	memset(st->atlas, 0, sizeof st->atlas);
	st->atlas_cx = 1;
	st->atlas_cy = 1;
	st->atlas_shelf_h = 0;
	if (st->gpu)
		egfx_gpu_2d_atlas_reset(st->gpu);
}

static uint64_t
term_hash_u64 (uint64_t x)
{
	x ^= x >> 30;
	x *= 0xbf58476d1ce4e5b9ULL;
	x ^= x >> 27;
	x *= 0x94d049bb133111ebULL;
	x ^= x >> 31;
	return x ? x : 1ULL;
}

static uint64_t
term_hash_utf8_key (const char *utf8, uint32_t tflags, int sz_q, int sc_q, uint64_t tag)
{
	uint64_t h = 14695981039346656037ULL ^ tag;
	for (const unsigned char *p = (const unsigned char *) utf8; *p; p++) {
		h ^= (uint64_t) (*p);
		h *= 1099511628211ULL;
	}
	h ^= ((uint64_t) (tflags & 0x0Fu) << 1)
	   ^ ((uint64_t) (sz_q & 0xFFFF) << 8)
	   ^ ((uint64_t) (sc_q & 0xFFF) << 24);
	return term_hash_u64(h);
}

/* Upload an RGBA8 bitmap into the 2048x2048 shelf-packed atlas.
   When `extrude_edges' is true, allocates a 1px clamped border around the
   sub-image so GPU bilinear sampling at cell boundaries never bleeds alpha 0. */
static term_glyph_t *
term_atlas_store_rgba (term_state_t *st, term_glyph_t *g, uint64_t raw_k,
                       const uint8_t *rgba, int gw, int gh,
                       bool is_col, bool is_tile, bool extrude_edges,
                       const egfx_text_glyph_metrics_t *gm, bool allow_reset)
{
	int pad = extrude_edges ? 1 : 0;
	int up_w = gw + pad * 2;
	int up_h = gh + pad * 2;
	if (up_w <= 0 || up_h <= 0 || up_w + 2 > TERM_ATLAS_SIZE || up_h + 2 > TERM_ATLAS_SIZE)
		return NULL;

	if (st->atlas_cx + up_w + 1 > TERM_ATLAS_SIZE) {
		st->atlas_cx = 1;
		st->atlas_cy += st->atlas_shelf_h + 1;
		st->atlas_shelf_h = 0;
	}
	if (st->atlas_cy + up_h + 1 > TERM_ATLAS_SIZE) {
		if (allow_reset)
			term_atlas_clear(st);
		return NULL;
	}

	if (!extrude_edges) {
		egfx_gpu_2d_atlas_upload(st->gpu, st->atlas_cx, st->atlas_cy, gw, gh, rgba);
	} else {
		uint8_t *ext = malloc((size_t) up_w * (size_t) up_h * 4u);
		if (!ext)
			return NULL;
		for (int y = 0; y < up_h; y++) {
			int sy = (y == 0) ? 0 : ((y > gh) ? (gh - 1) : (y - 1));
			const uint8_t *srow = rgba + (size_t) sy * (size_t) gw * 4u;
			uint8_t *drow = ext + (size_t) y * (size_t) up_w * 4u;
			memcpy(drow, srow, 4u);
			memcpy(drow + 4u, srow, (size_t) gw * 4u);
			memcpy(drow + (size_t) (gw + 1) * 4u, srow + (size_t) (gw - 1) * 4u, 4u);
		}
		egfx_gpu_2d_atlas_upload(st->gpu, st->atlas_cx, st->atlas_cy, up_w, up_h, ext);
		free(ext);
	}

	int inner_x = st->atlas_cx + pad;
	int inner_y = st->atlas_cy + pad;
	g->used = true;
	g->key = raw_k;
	g->phys_w = gw;
	g->phys_h = gh;
	g->baseline_from_top_px = gm ? gm->baseline_from_top_px : 0.0f;
	g->left_origin_px = gm ? gm->left_origin_px : 0.0f;
	g->advance_px = gm ? gm->advance_px : (float) gw;
	g->u0 = (float) inner_x / (float) TERM_ATLAS_SIZE;
	g->v0 = (float) inner_y / (float) TERM_ATLAS_SIZE;
	g->du = (float) gw / (float) TERM_ATLAS_SIZE;
	g->dv = (float) gh / (float) TERM_ATLAS_SIZE;
	g->is_color = is_col;
	g->is_tile = is_tile;

	st->atlas_cx += up_w + 1;
	if (up_h > st->atlas_shelf_h)
		st->atlas_shelf_h = up_h;
	return g;
}

static const term_glyph_t *
term_atlas_lookup_utf8 (term_state_t *st, const char *utf8, uint32_t tflags,
                        float scale, bool allow_reset)
{
	if (!utf8 || !utf8[0])
		return NULL;
	int sz_q = (int) lroundf(st->font_size * 2.0f);
	int sc_q = (int) lroundf(scale * 100.0f);
	uint64_t raw_k = term_hash_utf8_key(utf8, tflags, sz_q, sc_q, TERM_KEY_TAG_TEXT);
	uint32_t mask = TERM_ATLAS_CAP - 1u;
	uint32_t slot = (uint32_t) raw_k & mask;

	for (uint32_t p = 0; p < TERM_ATLAS_CAP; p++) {
		term_glyph_t *g = &st->atlas[(slot + p) & mask];
		if (!g->used) {
			uint8_t *rgba = NULL;
			int gw = 0, gh = 0;
			bool is_col = false;
			egfx_text_glyph_metrics_t gm;
			memset(&gm, 0, sizeof gm);
			if (!egfx_text_rasterize_glyph(utf8, st->font_size, scale, st->font_family,
			                               tflags, NULL, &rgba, &gw, &gh, &is_col, &gm)
			    || !rgba || gw <= 0 || gh <= 0) {
				free(rgba);
				return NULL;
			}
			term_glyph_t *res = term_atlas_store_rgba(
				st, g, raw_k, rgba, gw, gh, is_col, false, false, &gm, allow_reset);
			free(rgba);
			return res;
		}
		if (g->key == raw_k)
			return g;
	}
	if (allow_reset)
		term_atlas_clear(st);
	return NULL;
}

static const term_glyph_t *
term_atlas_lookup (term_state_t *st, uint32_t cp, uint32_t tflags, float scale, bool allow_reset)
{
	char u8[5];
	term_utf8_encode(cp, u8);
	return term_atlas_lookup_utf8(st, u8, tflags, scale, allow_reset);
}

/* Channel A2: 4x4 MSAA supersampled curved Powerline pill-caps (`U+E0B4..U+E0B7':
   `   ').  Rasterized once per physical cell dimension `(cw_px x ch_px)'
   with 1px clamped edge extrusion so pill transitions meet adjacent cell
   backgrounds with mathematical precision and zero font dependency. */
static const term_glyph_t *
term_atlas_lookup_curved_pill (term_state_t *st, uint32_t cp, bool allow_reset)
{
	int w = st->cell_phys_w;
	int h = st->cell_phys_h;
	if (w < 2 || h < 2)
		return NULL;
	uint64_t raw_k = term_hash_u64(
		TERM_KEY_TAG_PROC_TILE
		^ ((uint64_t) cp)
		^ ((uint64_t) (w & 0xFFFF) << 24)
		^ ((uint64_t) (h & 0xFFFF) << 40));
	uint32_t mask = TERM_ATLAS_CAP - 1u;
	uint32_t slot = (uint32_t) raw_k & mask;

	for (uint32_t p = 0; p < TERM_ATLAS_CAP; p++) {
		term_glyph_t *g = &st->atlas[(slot + p) & mask];
		if (!g->used) {
			uint8_t *rgba = calloc((size_t) w * (size_t) h * 4u, 1);
			if (!rgba)
				return NULL;
			bool is_left = (cp == 0xE0B6u || cp == 0xE0B7u);
			bool is_outline = (cp == 0xE0B5u || cp == 0xE0B7u);
			float rx = (float) w;
			float ry = (float) h * 0.5f;
			float cy = ry;
			float half_lw = fmaxf(0.65f, roundf((float) w * 0.13f) * 0.5f);

			for (int py = 0; py < h; py++) {
				for (int px = 0; px < w; px++) {
					int cov = 0;
					for (int sy = 0; sy < 4; sy++) {
						float y = (float) py + ((float) sy + 0.5f) * 0.25f;
						float dy = y - cy;
						float ny = dy / ry;
						for (int sx = 0; sx < 4; sx++) {
							float sample_x = (float) px + ((float) sx + 0.5f) * 0.25f;
							float x = is_left ? ((float) w - sample_x) : sample_x;
							float nx = x / rx;
							float f = nx * nx + ny * ny - 1.0f;
							if (!is_outline) {
								if (f <= 0.0f)
									cov++;
							} else {
								float gx = 2.0f * x / (rx * rx);
								float gy = 2.0f * dy / (ry * ry);
								float grad = sqrtf(gx * gx + gy * gy);
								float dist = fabsf(f) / fmaxf(grad, 1e-5f);
								if (dist <= half_lw)
									cov++;
							}
						}
					}
					if (cov > 0) {
						uint8_t a = (uint8_t) ((cov * 255 + 8) / 16);
						uint8_t *dst = rgba + ((size_t) py * (size_t) w + (size_t) px) * 4u;
						dst[0] = a;
						dst[1] = a;
						dst[2] = a;
						dst[3] = a;
					}
				}
			}
			term_glyph_t *res = term_atlas_store_rgba(
				st, g, raw_k, rgba, w, h, false, true, true, NULL, allow_reset);
			free(rgba);
			return res;
		}
		if (g->key == raw_k)
			return g;
	}
	if (allow_reset)
		term_atlas_clear(st);
	return NULL;
}

/* Channel B: Cell-spanning decorative tile glyphs (`U+E0A3', `U+E0C0..U+E0D7'
   Powerline Extra flames/waves/pixelated fades, `U+EE00..U+EE0B' Nerd Font
   progress segments, `U+1FB3C..U+1FBFF' Legacy Computing diagonals).
   Crops transparent rasterizer padding down to the tight ink bounding box and
   uploads with 1px edge extrusion so tiles span the full cell edge-to-edge. */
static bool
term_is_font_tile_cp (uint32_t cp)
{
	return cp == 0xE0A3u
	    || (cp >= 0xE0C0u && cp <= 0xE0D7u)
	    || (cp >= 0xEE00u && cp <= 0xEE0Bu)
	    || (cp >= 0x1FB3Cu && cp <= 0x1FBFFu);
}

static const term_glyph_t *
term_atlas_lookup_font_tile (term_state_t *st, uint32_t cp, float scale, bool allow_reset)
{
	char u8[5];
	term_utf8_encode(cp, u8);
	int sz_q = (int) lroundf(st->font_size * 2.0f);
	int sc_q = (int) lroundf(scale * 100.0f);
	uint64_t raw_k = term_hash_utf8_key(u8, 0, sz_q, sc_q, TERM_KEY_TAG_FONT_TILE);
	uint32_t mask = TERM_ATLAS_CAP - 1u;
	uint32_t slot = (uint32_t) raw_k & mask;

	for (uint32_t p = 0; p < TERM_ATLAS_CAP; p++) {
		term_glyph_t *g = &st->atlas[(slot + p) & mask];
		if (!g->used) {
			uint8_t *rgba = NULL;
			int gw = 0, gh = 0;
			bool is_col = false;
			egfx_text_glyph_metrics_t gm;
			memset(&gm, 0, sizeof gm);
			if (!egfx_text_rasterize_glyph(u8, st->font_size, scale, st->font_family,
			                               0, NULL, &rgba, &gw, &gh, &is_col, &gm)
			    || !rgba || gw <= 0 || gh <= 0) {
				free(rgba);
				return NULL;
			}
			int ix0 = gw, iy0 = gh, ix1 = -1, iy1 = -1;
			for (int y = 0; y < gh; y++) {
				const uint8_t *row = rgba + (size_t) y * (size_t) gw * 4u;
				for (int x = 0; x < gw; x++) {
					if (row[x * 4 + 3] > 8u) {
						if (x < ix0) ix0 = x;
						if (x > ix1) ix1 = x;
						if (y < iy0) iy0 = y;
						if (y > iy1) iy1 = y;
					}
				}
			}
			if (ix1 < ix0 || iy1 < iy0) {
				free(rgba);
				return NULL;
			}
			int cw_crop = ix1 - ix0 + 1;
			int ch_crop = iy1 - iy0 + 1;
			uint8_t *crop = malloc((size_t) cw_crop * (size_t) ch_crop * 4u);
			if (!crop) {
				free(rgba);
				return NULL;
			}
			for (int y = 0; y < ch_crop; y++) {
				memcpy(crop + (size_t) y * (size_t) cw_crop * 4u,
				       rgba + ((size_t) (iy0 + y) * (size_t) gw + (size_t) ix0) * 4u,
				       (size_t) cw_crop * 4u);
			}
			free(rgba);
			term_glyph_t *res = term_atlas_store_rgba(
				st, g, raw_k, crop, cw_crop, ch_crop, is_col, true, true, NULL, allow_reset);
			free(crop);
			return res;
		}
		if (g->key == raw_k)
			return g;
	}
	if (allow_reset)
		term_atlas_clear(st);
	return NULL;
}

static float *
term_alloc_shape_row (float **buf, int *count, int *cap)
{
	if (*count >= *cap) {
		int nc = *cap ? (*cap * 2) : 512;
		float *nb = realloc(*buf, (size_t) nc * 36u * sizeof(float));
		if (!nb)
			return NULL;
		*buf = nb;
		*cap = nc;
	}
	float *dst = *buf + (size_t) (*count) * 36u;
	memset(dst, 0, 36u * sizeof(float));
	(*count)++;
	return dst;
}

static void
term_push_rect (float **buf, int *count, int *cap,
                float x, float y, float w, float h, float radius,
                const float rgba[4], const float clip[4])
{
	if (w <= 0.0f || h <= 0.0f || rgba[3] <= 0.001f)
		return;
	float *dst = term_alloc_shape_row(buf, count, cap);
	if (!dst)
		return;
	dst[0]  = (radius > 0.0f) ? 2.0f : 1.0f;
	dst[1]  = x;
	dst[2]  = y;
	dst[3]  = w;
	dst[4]  = h;
	dst[9]  = radius;
	dst[12] = rgba[0];
	dst[13] = rgba[1];
	dst[14] = rgba[2];
	dst[15] = rgba[3];
	if (clip) {
		dst[20] = clip[0];
		dst[21] = clip[1];
		dst[22] = clip[2];
		dst[23] = clip[3];
	}
}

static void
term_push_stroked_rrect (float **buf, int *count, int *cap,
                         float x, float y, float w, float h,
                         float radius, float lw,
                         const float rgba[4], const float clip[4])
{
	if (w <= 0.0f || h <= 0.0f || lw <= 0.0f || rgba[3] <= 0.001f)
		return;
	float *dst = term_alloc_shape_row(buf, count, cap);
	if (!dst)
		return;
	dst[0]  = 2.0f;
	dst[1]  = x;
	dst[2]  = y;
	dst[3]  = w;
	dst[4]  = h;
	dst[9]  = radius;
	dst[10] = lw;
	dst[16] = rgba[0];
	dst[17] = rgba[1];
	dst[18] = rgba[2];
	dst[19] = rgba[3];
	if (clip) {
		dst[20] = clip[0];
		dst[21] = clip[1];
		dst[22] = clip[2];
		dst[23] = clip[3];
	}
}

static void
term_push_line (float **buf, int *count, int *cap,
                float x0, float y0, float x1, float y1, float lw,
                const float rgba[4], const float clip[4])
{
	if (lw <= 0.0f || rgba[3] <= 0.001f)
		return;
	float *dst = term_alloc_shape_row(buf, count, cap);
	if (!dst)
		return;
	dst[0]  = 4.0f;
	dst[1]  = x0;
	dst[2]  = y0;
	dst[3]  = x1;
	dst[4]  = y1;
	dst[10] = lw;
	dst[16] = rgba[0];
	dst[17] = rgba[1];
	dst[18] = rgba[2];
	dst[19] = rgba[3];
	if (clip) {
		dst[20] = clip[0];
		dst[21] = clip[1];
		dst[22] = clip[2];
		dst[23] = clip[3];
	}
}

static void
term_push_triangle (float **buf, int *count, int *cap,
                    float x0, float y0, float x1, float y1, float x2, float y2,
                    const float rgba[4], const float clip[4])
{
	if (rgba[3] <= 0.001f)
		return;
	float *dst = term_alloc_shape_row(buf, count, cap);
	if (!dst)
		return;
	dst[0]  = 6.0f;
	dst[1]  = x0;
	dst[2]  = y0;
	dst[3]  = x1;
	dst[4]  = y1;
	dst[5]  = x2;
	dst[6]  = y2;
	dst[12] = rgba[0];
	dst[13] = rgba[1];
	dst[14] = rgba[2];
	dst[15] = rgba[3];
	if (clip) {
		dst[20] = clip[0];
		dst[21] = clip[1];
		dst[22] = clip[2];
		dst[23] = clip[3];
	}
}

static void
term_intersect_clip (const float a[4], const float b[4], float out[4])
{
	if (!b) {
		memcpy(out, a, 4u * sizeof(float));
		return;
	}
	float x1 = fmaxf(a[0], b[0]);
	float y1 = fmaxf(a[1], b[1]);
	float x2 = fminf(a[0] + a[2], b[0] + b[2]);
	float y2 = fminf(a[1] + a[3], b[1] + b[3]);
	out[0] = x1;
	out[1] = y1;
	out[2] = fmaxf(0.0f, x2 - x1);
	out[3] = fmaxf(0.0f, y2 - y1);
}

static void
term_emit_underline (float **buf, int *count, int *cap,
                     uint8_t ul_style, float x, float y, float w, float ch,
                     float baseline_y, float descent, float scale,
                     const float rgba[4], const float clip[4])
{
	float px = 1.0f / fmaxf(scale, 1.0f);
	float thick = fmaxf(px, roundf(scale) * px);
	float uy_raw = fminf(y + ch - thick * 1.5f,
	                     y + baseline_y + fmaxf(1.5f, descent * 0.45f));
	float uy = floorf(uy_raw * scale + 0.5f) / scale;
	switch (ul_style) {
	case 2: /* double */
		term_push_rect(buf, count, cap, x, fmaxf(y, uy - thick * 1.5f), w, thick, 0.0f, rgba, clip);
		term_push_rect(buf, count, cap, x, fminf(y + ch - thick, uy + thick * 0.5f), w, thick, 0.0f, rgba, clip);
		break;
	case 3: { /* curly / undercurl */
		float step = 2.0f;
		float amp = 1.15f;
		float cy = fminf(y + ch - 2.0f, uy);
		for (float dx = 0.0f; dx < w; dx += step) {
			float phase = (x + dx) * 0.85f;
			float dy = sinf(phase) * amp;
			float seg = fminf(step + 0.35f, w - dx);
			term_push_rect(buf, count, cap, x + dx, cy + dy, seg, 1.15f, 0.5f, rgba, clip);
		}
		break;
	}
	case 4: { /* dotted */
		for (float dx = 0.0f; dx < w; dx += 3.0f) {
			float seg = fminf(1.5f, w - dx);
			term_push_rect(buf, count, cap, x + dx, uy, seg, 1.2f, 0.5f, rgba, clip);
		}
		break;
	}
	case 5: { /* dashed */
		for (float dx = 0.0f; dx < w; dx += 5.5f) {
			float seg = fminf(3.5f, w - dx);
			term_push_rect(buf, count, cap, x + dx, uy, seg, thick, 0.0f, rgba, clip);
		}
		break;
	}
	default: /* straight (1) */
		term_push_rect(buf, count, cap, x, uy, w, thick, 0.0f, rgba, clip);
		break;
	}
}

static void
term_push_glyph_quad (term_state_t *st, int *count,
                      float x, float y, float w, float h,
                      const term_glyph_t *g, const float rgba[4],
                      const float clip[4])
{
	if (*count >= st->label_cap) {
		int nc = st->label_cap ? (st->label_cap * 2) : 1024;
		float *nb = realloc(st->label_buf, (size_t) nc * 16u * sizeof(float));
		if (!nb)
			return;
		st->label_buf = nb;
		st->label_cap = nc;
	}
	float *dst = st->label_buf + (size_t) (*count) * 16u;
	dst[0]  = x;
	dst[1]  = y;
	dst[2]  = w;
	dst[3]  = h;
	dst[4]  = g->u0;
	dst[5]  = g->v0;
	dst[6]  = g->is_color ? -g->du : g->du;
	dst[7]  = g->dv;
	dst[8]  = rgba[0];
	dst[9]  = rgba[1];
	dst[10] = rgba[2];
	dst[11] = rgba[3];
	dst[12] = clip[0];
	dst[13] = clip[1];
	dst[14] = clip[2];
	dst[15] = clip[3];
	(*count)++;
}

/* Packed 4-direction arm table for `U+250C..U+256C' (0=none, 1=light, 2=heavy, 3=double).
   Encoded per codepoint as `(L << 6) | (R << 4) | (U << 2) | D'. */
#define BX(l, r, u, d) ((uint8_t) (((l) << 6) | ((r) << 4) | ((u) << 2) | (d)))
static const uint8_t k_box_arms_250c_256c[97] = {
	/* 250C..250F: ┌ ┍ ┎ ┏ */ BX(0,1,0,1), BX(0,2,0,1), BX(0,1,0,2), BX(0,2,0,2),
	/* 2510..2513: ┐ ┑ ┒ ┓ */ BX(1,0,0,1), BX(2,0,0,1), BX(1,0,0,2), BX(2,0,0,2),
	/* 2514..2517: └ ┕ ┖ ┗ */ BX(0,1,1,0), BX(0,2,1,0), BX(0,1,2,0), BX(0,2,2,0),
	/* 2518..251B: ┘ ┙ ┚ ┛ */ BX(1,0,1,0), BX(2,0,1,0), BX(1,0,2,0), BX(2,0,2,0),
	/* 251C..2523: ├ ┝ ┞ ┟ ┠ ┡ ┢ ┣ */
	BX(0,1,1,1), BX(0,2,1,1), BX(0,1,2,1), BX(0,1,1,2),
	BX(0,1,2,2), BX(0,2,2,1), BX(0,2,1,2), BX(0,2,2,2),
	/* 2524..252B: ┤ ┥ ┦ ┧ ┨ ┩ ┪ ┫ */
	BX(1,0,1,1), BX(2,0,1,1), BX(1,0,2,1), BX(1,0,1,2),
	BX(1,0,2,2), BX(2,0,2,1), BX(2,0,1,2), BX(2,0,2,2),
	/* 252C..2533: ┬ ┭ ┮ ┯ ┰ ┱ ┲ ┳ */
	BX(1,1,0,1), BX(2,1,0,1), BX(1,2,0,1), BX(2,2,0,1),
	BX(1,1,0,2), BX(2,1,0,2), BX(1,2,0,2), BX(2,2,0,2),
	/* 2534..253B: ┴ ┵ ┶ ┷ ┸ ┹ ┺ ┻ */
	BX(1,1,1,0), BX(2,1,1,0), BX(1,2,1,0), BX(2,2,1,0),
	BX(1,1,2,0), BX(2,1,2,0), BX(1,2,2,0), BX(2,2,2,0),
	/* 253C..254B: ┼ ┽ ┾ ┿ ╀ ╁ ╂ ╃ ╄ ╅ ╆ ╇ ╈ ╉ ╊ ╋ */
	BX(1,1,1,1), BX(2,1,1,1), BX(1,2,1,1), BX(2,2,1,1),
	BX(1,1,2,1), BX(1,1,1,2), BX(1,1,2,2), BX(2,1,2,1),
	BX(1,2,2,1), BX(2,1,1,2), BX(1,2,1,2), BX(2,2,2,1),
	BX(2,2,1,2), BX(2,1,2,2), BX(1,2,2,2), BX(2,2,2,2),
	/* 254C..254F: ╌ ╍ ╎ ╏ (handled as dashed before table) */ 0, 0, 0, 0,
	/* 2550..2553: ═ ║ ╒ ╓ */ BX(3,3,0,0), BX(0,0,3,3), BX(0,3,0,1), BX(0,1,0,3),
	/* 2554..2557: ╔ ╕ ╖ ╗ */ BX(0,3,0,3), BX(3,0,0,1), BX(1,0,0,3), BX(3,0,0,3),
	/* 2558..255B: ╘ ╙ ╚ ╛ */ BX(0,3,1,0), BX(0,1,3,0), BX(0,3,3,0), BX(3,0,1,0),
	/* 255C..255F: ╜ ╝ ╞ ╟ */ BX(1,0,3,0), BX(3,0,3,0), BX(0,3,1,1), BX(0,1,3,3),
	/* 2560..2563: ╠ ╡ ╢ ╣ */ BX(0,3,3,3), BX(3,0,1,1), BX(1,0,3,3), BX(3,0,3,3),
	/* 2564..2567: ╤ ╥ ╦ ╧ */ BX(3,3,0,1), BX(1,1,0,3), BX(3,3,0,3), BX(3,3,1,0),
	/* 2568..256C: ╨ ╩ ╪ ╫ ╬ */ BX(1,1,3,0), BX(3,3,3,0), BX(3,3,1,1), BX(1,1,3,3), BX(3,3,3,3)
};
#undef BX

/* Channel A1: Procedural vector tile engine covering:
   - Box Drawing (`U+2500..U+257F': light, heavy, dashed, double-line, rounded, diagonal)
   - Block Elements (`U+2580..U+259F': eighths, edges, shades, 2x2 quadrants)
   - Geometric Corner Triangles (`U+25E2..U+25E5': `◢ ◣ ◤ ◥')
   - Braille Patterns (`U+2800..U+28FF': 2x4 dot matrix)
   - Powerline Triangles & Slashes (`U+E0B0..U+E0B3', `U+E0B8..U+E0BF')
   - Legacy Computing Sextants (`U+1FB00..U+1FB3B': all 60 2x3 sub-cell matrices) */
static bool
term_emit_procedural_tile (float **buf, int *count, int *cap,
                           uint32_t cp, float x, float y, float cw, float ch,
                           float scale, const float fg[4], const float clip[4])
{
	float px = 1.0f / fmaxf(scale, 1.0f);
	float lw_px = fmaxf(1.0f, roundf(cw * scale * 0.13f));
	float hw_px = fmaxf(lw_px + 1.0f, roundf(lw_px * 1.85f));
	float lw = lw_px * px;
	float hw = hw_px * px;

	/* Braille 2x4 dot matrix (`U+2800..U+28FF') */
	if (cp >= 0x2800u && cp <= 0x28FFu) {
		uint32_t bits = cp - 0x2800u;
		if (bits == 0u)
			return true;
		static const uint8_t k_bit_col[8] = { 0, 0, 0, 1, 1, 1, 0, 1 };
		static const uint8_t k_bit_row[8] = { 0, 1, 2, 0, 1, 2, 3, 3 };
		float dot_d = fmaxf(1.6f, fminf(cw * 0.28f, ch * 0.15f));
		float rad = dot_d * 0.5f;
		float col_x[2] = { x + cw * 0.28f - rad, x + cw * 0.72f - rad };
		float row_y[4] = {
			y + ch * 0.16f - rad,
			y + ch * 0.38f - rad,
			y + ch * 0.60f - rad,
			y + ch * 0.82f - rad
		};
		for (int b = 0; b < 8; b++) {
			if (bits & (1u << b))
				term_push_rect(buf, count, cap,
				               col_x[k_bit_col[b]], row_y[k_bit_row[b]],
				               dot_d, dot_d, rad, fg, clip);
		}
		return true;
	}

	/* Powerline triangles, chevrons & diagonal wedges (`U+E0B0..U+E0B3', `U+E0B8..U+E0BF') */
	if ((cp >= 0xE0B0u && cp <= 0xE0B3u) || (cp >= 0xE0B8u && cp <= 0xE0BFu)) {
		float cell_rect[4] = { x, y, cw, ch };
		float cclip[4];
		term_intersect_clip(cell_rect, clip, cclip);
		if (cclip[2] <= 0.0f || cclip[3] <= 0.0f)
			return true;
		float my = y + ch * 0.5f;
		float pl_lw = fmaxf(lw, 1.35f * px);
		switch (cp) {
		case 0xE0B0u: /*  right solid triangle */
			term_push_triangle(buf, count, cap, x, y, x + cw, my, x, y + ch, fg, cclip);
			return true;
		case 0xE0B1u: /*  right thin chevron */
			term_push_line(buf, count, cap, x, y, x + cw - pl_lw * 0.5f, my, pl_lw, fg, cclip);
			term_push_line(buf, count, cap, x + cw - pl_lw * 0.5f, my, x, y + ch, pl_lw, fg, cclip);
			return true;
		case 0xE0B2u: /*  left solid triangle */
			term_push_triangle(buf, count, cap, x + cw, y, x + cw, y + ch, x, my, fg, cclip);
			return true;
		case 0xE0B3u: /*  left thin chevron */
			term_push_line(buf, count, cap, x + cw, y, x + pl_lw * 0.5f, my, pl_lw, fg, cclip);
			term_push_line(buf, count, cap, x + pl_lw * 0.5f, my, x + cw, y + ch, pl_lw, fg, cclip);
			return true;
		case 0xE0B8u: /*  lower-left triangle */
			term_push_triangle(buf, count, cap, x, y, x + cw, y + ch, x, y + ch, fg, cclip);
			return true;
		case 0xE0BAu: /*  lower-right triangle */
			term_push_triangle(buf, count, cap, x + cw, y, x + cw, y + ch, x, y + ch, fg, cclip);
			return true;
		case 0xE0BCu: /*  upper-left triangle */
			term_push_triangle(buf, count, cap, x, y, x + cw, y, x, y + ch, fg, cclip);
			return true;
		case 0xE0BEu: /*  upper-right triangle */
			term_push_triangle(buf, count, cap, x, y, x + cw, y, x + cw, y + ch, fg, cclip);
			return true;
		case 0xE0B9u: case 0xE0BFu: /*   backslash diagonal */
			term_push_line(buf, count, cap, x, y, x + cw, y + ch, pl_lw, fg, cclip);
			return true;
		case 0xE0BBu: case 0xE0BDu: /*   forward-slash diagonal */
			term_push_line(buf, count, cap, x + cw, y, x, y + ch, pl_lw, fg, cclip);
			return true;
		default:
			return false;
		}
	}

	/* Geometric corner triangles (`U+25E2..U+25E5': `◢ ◣ ◤ ◥') */
	if (cp >= 0x25E2u && cp <= 0x25E5u) {
		float cell_rect[4] = { x, y, cw, ch };
		float cclip[4];
		term_intersect_clip(cell_rect, clip, cclip);
		if (cclip[2] <= 0.0f || cclip[3] <= 0.0f)
			return true;
		switch (cp) {
		case 0x25E2u: /* ◢ */
			term_push_triangle(buf, count, cap, x + cw, y, x + cw, y + ch, x, y + ch, fg, cclip);
			return true;
		case 0x25E3u: /* ◣ */
			term_push_triangle(buf, count, cap, x, y, x + cw, y + ch, x, y + ch, fg, cclip);
			return true;
		case 0x25E4u: /* ◤ */
			term_push_triangle(buf, count, cap, x, y, x + cw, y, x, y + ch, fg, cclip);
			return true;
		case 0x25E5u: /* ◥ */
			term_push_triangle(buf, count, cap, x, y, x + cw, y, x + cw, y + ch, fg, cclip);
			return true;
		}
	}

	/* Legacy Computing 2x3 Sextants (`U+1FB00..U+1FB3B') */
	if (cp >= 0x1FB00u && cp <= 0x1FB3Bu) {
		uint32_t mask = (cp - 0x1FB00u) + 1u;
		if (mask >= 0x15u) mask++;
		if (mask >= 0x2Au) mask++;
		float xs[3] = { x, x + cw * 0.5f, x + cw };
		float ys[4] = { y, y + ch / 3.0f, y + (ch * 2.0f) / 3.0f, y + ch };
		for (int b = 0; b < 6; b++) {
			if (mask & (1u << b)) {
				int col = b & 1;
				int row = b >> 1;
				term_push_rect(buf, count, cap,
				               xs[col], ys[row],
				               xs[col + 1] - xs[col], ys[row + 1] - ys[row],
				               0.0f, fg, clip);
			}
		}
		return true;
	}

	if (cp < 0x2500u || cp > 0x259Fu)
		return false;

	/* Block Elements (`U+2580..U+259F': eighths, edges, shades, quadrants) */
	if (cp >= 0x2580u && cp <= 0x259Fu) {
		if (cp == 0x2580u) {
			term_push_rect(buf, count, cap, x, y, cw, ch * 0.5f, 0.0f, fg, clip);
			return true;
		}
		if (cp >= 0x2581u && cp <= 0x2588u) {
			float frac = (float) (cp - 0x2580u) / 8.0f;
			term_push_rect(buf, count, cap, x, y + ch * (1.0f - frac), cw, ch * frac, 0.0f, fg, clip);
			return true;
		}
		if (cp >= 0x2589u && cp <= 0x258Fu) {
			float frac = (float) (8u - (cp - 0x2588u)) / 8.0f;
			term_push_rect(buf, count, cap, x, y, cw * frac, ch, 0.0f, fg, clip);
			return true;
		}
		if (cp == 0x2590u) {
			term_push_rect(buf, count, cap, x + cw * 0.5f, y, cw * 0.5f, ch, 0.0f, fg, clip);
			return true;
		}
		if (cp >= 0x2591u && cp <= 0x2593u) {
			float sh[4] = { fg[0], fg[1], fg[2], fg[3] * (cp == 0x2591u ? 0.25f : (cp == 0x2592u ? 0.50f : 0.75f)) };
			term_push_rect(buf, count, cap, x, y, cw, ch, 0.0f, sh, clip);
			return true;
		}
		if (cp == 0x2594u) { /* ▔ upper one eighth */
			term_push_rect(buf, count, cap, x, y, cw, ch * 0.125f, 0.0f, fg, clip);
			return true;
		}
		if (cp == 0x2595u) { /* ▕ right one eighth */
			term_push_rect(buf, count, cap, x + cw * 0.875f, y, cw * 0.125f, ch, 0.0f, fg, clip);
			return true;
		}
		/* 2x2 Quadrants (`U+2596..U+259F': bit0=TL, bit1=TR, bit2=BL, bit3=BR) */
		static const uint8_t k_quad_masks[10] = {
			0x04, /* 2596 ▖ BL */
			0x08, /* 2597 ▗ BR */
			0x01, /* 2598 ▘ TL */
			0x0D, /* 2599 ▙ TL+BL+BR */
			0x09, /* 259A ▚ TL+BR */
			0x07, /* 259B ▛ TL+TR+BL */
			0x0B, /* 259C ▜ TL+TR+BR */
			0x02, /* 259D ▝ TR */
			0x06, /* 259E ▞ TR+BL */
			0x0E  /* 259F ▟ TR+BL+BR */
		};
		uint8_t qm = k_quad_masks[cp - 0x2596u];
		float hx = x + cw * 0.5f, hy = y + ch * 0.5f;
		if (qm & 0x01u) term_push_rect(buf, count, cap, x, y, hx - x, hy - y, 0.0f, fg, clip);
		if (qm & 0x02u) term_push_rect(buf, count, cap, hx, y, (x + cw) - hx, hy - y, 0.0f, fg, clip);
		if (qm & 0x04u) term_push_rect(buf, count, cap, x, hy, hx - x, (y + ch) - hy, 0.0f, fg, clip);
		if (qm & 0x08u) term_push_rect(buf, count, cap, hx, hy, (x + cw) - hx, (y + ch) - hy, 0.0f, fg, clip);
		return true;
	}

	float mx = x + floorf((cw - lw) * 0.5f * scale + 0.5f) / scale;
	float my = y + floorf((ch - lw) * 0.5f * scale + 0.5f) / scale;
	float hmx = x + floorf((cw - hw) * 0.5f * scale + 0.5f) / scale;
	float hmy = y + floorf((ch - hw) * 0.5f * scale + 0.5f) / scale;

	/* Straight & dashed horizontal/vertical lines (`U+2500..U+250B', `U+254C..U+254F') */
	if (cp <= 0x250Bu || (cp >= 0x254Cu && cp <= 0x254Fu)) {
		bool vert = (cp == 0x2502u || cp == 0x2503u || (cp >= 0x2506u && cp <= 0x2507u)
		             || (cp >= 0x250Au && cp <= 0x250Bu) || cp == 0x254Eu || cp == 0x254Fu);
		bool heavy = (cp & 1u) != 0u;
		float w = heavy ? hw : lw;
		float cx_l = heavy ? hmx : mx;
		float cy_l = heavy ? hmy : my;
		int segs = 1;
		if (cp == 0x254Cu || cp == 0x254Du || cp == 0x254Eu || cp == 0x254Fu) segs = 2;
		else if (cp >= 0x2504u && cp <= 0x2507u) segs = 3;
		else if (cp >= 0x2508u && cp <= 0x250Bu) segs = 4;
		if (segs == 1) {
			if (!vert) term_push_rect(buf, count, cap, x, cy_l, cw, w, 0.0f, fg, clip);
			else       term_push_rect(buf, count, cap, cx_l, y, w, ch, 0.0f, fg, clip);
		} else {
			float span = vert ? ch : cw;
			float step = span / (float) segs;
			float fill_len = step * 0.62f;
			for (int s = 0; s < segs; s++) {
				float off = (float) s * step + (step - fill_len) * 0.5f;
				if (!vert) term_push_rect(buf, count, cap, x + off, cy_l, fill_len, w, 0.0f, fg, clip);
				else       term_push_rect(buf, count, cap, cx_l, y + off, w, fill_len, 0.0f, fg, clip);
			}
		}
		return true;
	}

	/* True anti-aliased SDF quarter-circle rounded corners (`╭ ╮ ╯ ╰' `U+256D..U+2570') */
	if (cp >= 0x256Du && cp <= 0x2570u) {
		float xm = mx + lw * 0.5f;
		float ym = my + lw * 0.5f;
		float rad = fminf(cw, ch) * 0.5f;
		float cell_rect[4] = { x, y, cw, ch };
		float cclip[4];
		term_intersect_clip(cell_rect, clip, cclip);
		if (cclip[2] > 0.0f && cclip[3] > 0.0f) {
			float rx = xm, ry = ym;
			if (cp == 0x256Eu)      { rx = xm - cw * 2.0f; ry = ym; }
			else if (cp == 0x256Fu) { rx = xm - cw * 2.0f; ry = ym - ch * 2.0f; }
			else if (cp == 0x2570u) { rx = xm;             ry = ym - ch * 2.0f; }
			term_push_stroked_rrect(buf, count, cap,
			                        rx, ry, cw * 2.0f, ch * 2.0f,
			                        rad, lw, fg, cclip);
		}
		return true;
	}

	/* Diagonal cross & slashes (`╱ ╲ ╳' `U+2571..U+2573') */
	if (cp >= 0x2571u && cp <= 0x2573u) {
		float cell_rect[4] = { x, y, cw, ch };
		float cclip[4];
		term_intersect_clip(cell_rect, clip, cclip);
		if (cp == 0x2571u || cp == 0x2573u)
			term_push_line(buf, count, cap, x + cw, y, x, y + ch, lw, fg, cclip);
		if (cp == 0x2572u || cp == 0x2573u)
			term_push_line(buf, count, cap, x, y, x + cw, y + ch, lw, fg, cclip);
		return true;
	}

	/* Half-arms & light/heavy transitions (`U+2574..U+257F') or arm table (`U+250C..U+256C') */
	uint8_t l = 0, r = 0, u = 0, d = 0;
	if (cp >= 0x250Cu && cp <= 0x256Cu) {
		uint8_t packed = k_box_arms_250c_256c[cp - 0x250Cu];
		l = (packed >> 6) & 3u;
		r = (packed >> 4) & 3u;
		u = (packed >> 2) & 3u;
		d = packed & 3u;
	} else if (cp >= 0x2574u && cp <= 0x257Fu) {
		switch (cp) {
		case 0x2574u: l = 1; break;
		case 0x2575u: u = 1; break;
		case 0x2576u: r = 1; break;
		case 0x2577u: d = 1; break;
		case 0x2578u: l = 2; break;
		case 0x2579u: u = 2; break;
		case 0x257Au: r = 2; break;
		case 0x257Bu: d = 2; break;
		case 0x257Cu: l = 1; r = 2; break;
		case 0x257Du: u = 1; d = 2; break;
		case 0x257Eu: l = 2; r = 1; break;
		case 0x257Fu: u = 2; d = 1; break;
		}
	}
	if ((l | r | u | d) == 0u)
		return false;

	/* Double-line rail geometry (`3'): parallel rails separated by an open channel. */
	float off = fmaxf(lw, roundf(lw_px * 1.15f) * px);
	float x_lo = mx - off, x_hi = mx + off;
	float y_hi = my - off, y_lo = my + off;

	/* Single/heavy arms (`1' or `2') */
	if (l == 1 || l == 2) {
		float w = (l == 2) ? hw : lw;
		float cy_a = (l == 2) ? hmy : my;
		float x_end = (u == 3 || d == 3) ? (x_lo + lw) : ((r == 2 || u == 2 || d == 2) ? (hmx + hw) : (mx + lw));
		term_push_rect(buf, count, cap, x, cy_a, x_end - x, w, 0.0f, fg, clip);
	}
	if (r == 1 || r == 2) {
		float w = (r == 2) ? hw : lw;
		float cy_a = (r == 2) ? hmy : my;
		float x_beg = (u == 3 || d == 3) ? x_hi : ((l == 2 || u == 2 || d == 2) ? hmx : mx);
		term_push_rect(buf, count, cap, x_beg, cy_a, (x + cw) - x_beg, w, 0.0f, fg, clip);
	}
	if (u == 1 || u == 2) {
		float w = (u == 2) ? hw : lw;
		float cx_a = (u == 2) ? hmx : mx;
		float y_end = (l == 3 || r == 3) ? (y_hi + lw) : ((d == 2 || l == 2 || r == 2) ? (hmy + hw) : (my + lw));
		term_push_rect(buf, count, cap, cx_a, y, w, y_end - y, 0.0f, fg, clip);
	}
	if (d == 1 || d == 2) {
		float w = (d == 2) ? hw : lw;
		float cx_a = (d == 2) ? hmx : mx;
		float y_beg = (l == 3 || r == 3) ? y_lo : ((u == 2 || l == 2 || r == 2) ? hmy : my);
		term_push_rect(buf, count, cap, cx_a, y_beg, w, (y + ch) - y_beg, 0.0f, fg, clip);
	}

	/* Double arms (`3') with clean inner/outer corner miters */
	if (l == 3 && r == 3 && u != 3 && d != 3) {
		term_push_rect(buf, count, cap, x, y_hi, cw, lw, 0.0f, fg, clip);
		term_push_rect(buf, count, cap, x, y_lo, cw, lw, 0.0f, fg, clip);
	} else {
		if (l == 3) {
			float xe_hi = (u == 3) ? (x_lo + lw) : ((r == 3) ? (x + cw) : ((d == 3) ? (x_hi + lw) : (mx + lw)));
			float xe_lo = (d == 3) ? (x_lo + lw) : ((r == 3) ? (x + cw) : ((u == 3) ? (x_hi + lw) : (mx + lw)));
			if (!(r == 3 && u != 3))
				term_push_rect(buf, count, cap, x, y_hi, xe_hi - x, lw, 0.0f, fg, clip);
			if (!(r == 3 && d != 3))
				term_push_rect(buf, count, cap, x, y_lo, xe_lo - x, lw, 0.0f, fg, clip);
			if (r == 3 && u != 3)
				term_push_rect(buf, count, cap, x, y_hi, cw, lw, 0.0f, fg, clip);
			if (r == 3 && d != 3)
				term_push_rect(buf, count, cap, x, y_lo, cw, lw, 0.0f, fg, clip);
		}
		if (r == 3) {
			if (l != 3 || u == 3) {
				float xb_hi = (u == 3) ? x_hi : ((d == 3) ? x_lo : mx);
				term_push_rect(buf, count, cap, xb_hi, y_hi, (x + cw) - xb_hi, lw, 0.0f, fg, clip);
			}
			if (l != 3 || d == 3) {
				float xb_lo = (d == 3) ? x_hi : ((u == 3) ? x_lo : mx);
				term_push_rect(buf, count, cap, xb_lo, y_lo, (x + cw) - xb_lo, lw, 0.0f, fg, clip);
			}
		}
	}
	if (u == 3 && d == 3 && l != 3 && r != 3) {
		term_push_rect(buf, count, cap, x_lo, y, lw, ch, 0.0f, fg, clip);
		term_push_rect(buf, count, cap, x_hi, y, lw, ch, 0.0f, fg, clip);
	} else {
		if (u == 3) {
			if (d == 3 && l != 3)
				term_push_rect(buf, count, cap, x_lo, y, lw, ch, 0.0f, fg, clip);
			else {
				float ye_lo = (l == 3) ? (y_hi + lw) : ((r == 3) ? (y_lo + lw) : (my + lw));
				term_push_rect(buf, count, cap, x_lo, y, lw, ye_lo - y, 0.0f, fg, clip);
			}
			if (d == 3 && r != 3)
				term_push_rect(buf, count, cap, x_hi, y, lw, ch, 0.0f, fg, clip);
			else {
				float ye_hi = (r == 3) ? (y_hi + lw) : ((l == 3) ? (y_lo + lw) : (my + lw));
				term_push_rect(buf, count, cap, x_hi, y, lw, ye_hi - y, 0.0f, fg, clip);
			}
		}
		if (d == 3) {
			if (u != 3 || l == 3) {
				float yb_lo = (l == 3) ? y_lo : ((r == 3) ? y_hi : my);
				term_push_rect(buf, count, cap, x_lo, yb_lo, lw, (y + ch) - yb_lo, 0.0f, fg, clip);
			}
			if (u != 3 || r == 3) {
				float yb_hi = (r == 3) ? y_lo : ((l == 3) ? y_hi : my);
				term_push_rect(buf, count, cap, x_hi, yb_hi, lw, (y + ch) - yb_hi, 0.0f, fg, clip);
			}
		}
	}
	return true;
}

static bool
term_is_ligature_op (uint32_t cp)
{
	switch (cp) {
	case '!': case '#': case '$': case '%': case '&': case '*':
	case '+': case '-': case '.': case '/': case ':': case ';':
	case '<': case '=': case '>': case '?': case '@': case '\\':
	case '^': case '|': case '~':
		return true;
	default:
		return false;
	}
}

static bool
term_rgba_eq (const float a[4], const float b[4])
{
	return fabsf(a[0] - b[0]) < 1e-4f
	    && fabsf(a[1] - b[1]) < 1e-4f
	    && fabsf(a[2] - b[2]) < 1e-4f
	    && fabsf(a[3] - b[3]) < 1e-4f;
}

static void
term_refresh_metrics_locked (term_state_t *st, int phys_w, int phys_h, float scale)
{
	float sc = scale > 0.25f ? scale : 1.0f;
	if (fabsf(st->font_size - st->last_measured_size) > 0.05f
	    || fabsf(sc - st->last_measured_scale) > 0.005f
	    || strcmp(st->font_family, st->last_measured_family) != 0) {
		float mw = 8.0f, mh = 16.0f, asc = 12.0f, desc = 4.0f;
		int cw_px, ch_px, base_px;
		if (egfx_text_measure("M", st->font_size, st->font_family, 0,
		                      &mw, &mh, &asc, &desc)
		    && mw > 2.0f && mh > 4.0f) {
			cw_px = (int) lroundf(fmaxf(6.0f, mw) * sc);
			float line_h = fmaxf(mh, asc + desc);
			ch_px = (int) ceilf(fmaxf(12.0f, line_h * 1.16f) * sc);
			float asc_px = asc * sc;
			float desc_px = desc * sc;
			float lead_px = fmaxf(0.0f, (float) ch_px - (asc_px + desc_px));
			base_px = (int) lroundf(lead_px * 0.5f + asc_px);
			st->cell_ascent = asc_px / sc;
			st->cell_descent = desc_px / sc;
		} else {
			cw_px = (int) lroundf(fmaxf(6.0f, st->font_size * 0.60f) * sc);
			ch_px = (int) ceilf(fmaxf(12.0f, st->font_size * 1.35f) * sc);
			base_px = (int) lroundf((float) ch_px * 0.78f);
			st->cell_ascent = st->font_size * 0.85f;
			st->cell_descent = st->font_size * 0.25f;
		}
		if (cw_px < 4) cw_px = 4;
		if (ch_px < 8) ch_px = 8;
		if (base_px < 1) base_px = 1;
		if (base_px >= ch_px) base_px = ch_px - 1;

		st->cell_phys_w = cw_px;
		st->cell_phys_h = ch_px;
		st->pad_phys_x = (int) lroundf(TERM_PAD_X * sc);
		st->pad_phys_y = (int) lroundf(TERM_PAD_Y * sc);
		st->cell_w = (float) cw_px / sc;
		st->cell_h = (float) ch_px / sc;
		st->cell_baseline_y = (float) base_px / sc;

		if (st->last_measured_size > 0.0f)
			term_atlas_clear(st);
		st->last_measured_size = st->font_size;
		st->last_measured_scale = sc;
		snprintf(st->last_measured_family, sizeof st->last_measured_family,
		         "%s", st->font_family);
	}
	st->vp_phys_w = phys_w;
	st->vp_phys_h = phys_h;
	st->vp_scale = sc;
}

static bool
term_cell_selected (bool has_sel, int sr0, int sc0, int sr1, int sc1, int abs_r, int c)
{
	if (!has_sel)
		return false;
	if (abs_r < sr0 || abs_r > sr1)
		return false;
	if (sr0 == sr1)
		return c >= sc0 && c <= sc1;
	if (abs_r == sr0)
		return c >= sc0;
	if (abs_r == sr1)
		return c <= sc1;
	return true;
}

static bool
term_ensure_row_styles_locked (term_state_t *st, int cols)
{
	if (cols <= st->row_styles_cap)
		return true;
	int nc = st->row_styles_cap ? (st->row_styles_cap * 2) : 256;
	while (nc < cols) nc *= 2;
	term_col_style_t *nb = realloc(st->row_styles, (size_t) nc * sizeof *nb);
	if (!nb)
		return false;
	st->row_styles = nb;
	st->row_styles_cap = nc;
	return true;
}

static bool
term_render_internal (term_state_t *st, int phys_w, int phys_h,
                      uint8_t *grab_dst, int grab_w, int grab_h)
{
	if (!st || !st->gpu || phys_w <= 0 || phys_h <= 0)
		return false;

	egfx_surface_state_t sst;
	memset(&sst, 0, sizeof sst);
	if (st->host && st->host->get_surface_state)
		st->host->get_surface_state(st->surf, &sst);

	egfx_pmutex_lock(&st->mu);
	float scale = (st->override_scale > 0.25f)
		? st->override_scale
		: ((sst.scale > 0.1) ? (float) sst.scale
		   : (st->vp_scale > 0.1f ? st->vp_scale : 2.0f));
	float vp_w = (float) phys_w / scale;
	float vp_h = (float) phys_h / scale;

	int resize_r = 0, resize_c = 0;
	term_refresh_metrics_locked(st, phys_w, phys_h, scale);

	float cw = st->cell_w;
	float ch = st->cell_h;
	float pad_x = (float) st->pad_phys_x / scale;
	float pad_y = (float) st->pad_phys_y / scale;
	float avail_w = fmaxf(cw * 8.0f, vp_w - pad_x * 2.0f);
	float avail_h = fmaxf(ch * 2.0f, vp_h - pad_y * 2.0f);
	int want_cols = (int) floorf(avail_w / cw + 1e-4f);
	int want_rows = (int) floorf(avail_h / ch + 1e-4f);
	if (want_cols < 8) want_cols = 8;
	if (want_rows < 2) want_rows = 2;
	if (want_rows != st->rows || want_cols != st->cols) {
		term_grid_resize_locked(st, want_rows, want_cols);
		resize_r = want_rows;
		resize_c = want_cols;
	}
	term_ensure_row_styles_locked(st, st->cols);

	if (!st->groups_uploaded) {
		float ident[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
		egfx_gpu_2d_upload_groups(st->gpu, ident, 1);
		st->groups_uploaded = true;
	}

	float clip[4] = { pad_x, pad_y, (float) st->cols * cw, (float) st->rows * ch };
	int sb_n = st->alt_screen ? 0 : st->sb_count;
	float max_scroll = (float) sb_n * ch;
	if (st->scroll_px < 0.0f) st->scroll_px = 0.0f;
	if (st->scroll_px > max_scroll) st->scroll_px = max_scroll;
	float scroll_q = floorf(st->scroll_px * scale + 0.5f) / scale;

	float bottom_abs_y = (float) (sb_n + st->rows) * ch - scroll_q;
	float top_abs_y = bottom_abs_y - (float) st->rows * ch;
	int first_abs_r = (int) floorf(top_abs_y / ch);
	int last_abs_r  = (int) ceilf(bottom_abs_y / ch);
	if (first_abs_r < 0) first_abs_r = 0;
	if (last_abs_r > sb_n + st->rows) last_abs_r = sb_n + st->rows;

	int sr0 = 0, sc0 = 0, sr1 = -1, sc1 = -1;
	bool has_sel = st->has_selection;
	if (has_sel) {
		term_norm_selection(st, &sr0, &sc0, &sr1, &sc1);
		if (sr0 == sr1 && sc0 == sc1)
			has_sel = false;
	}

	int bg_n = 0, ov_n = 0, lbl_n = 0;
	for (int attempt = 0; attempt < 2; attempt++) {
		bg_n = 0; ov_n = 0; lbl_n = 0;
		bool atlas_overflow = false;

		int cur_abs_r = sb_n + st->cursor_r;
		bool draw_box_cursor_bg = (st->cursor_visible && st->focused
		                           && !st->preedit[0] && st->cursor_style == 1);

		for (int abs_r = first_abs_r; abs_r < last_abs_r; abs_r++) {
			const term_row_t *row = term_abs_row_locked(st, abs_r);
			if (!row)
				continue;
			float ry = pad_y + ((float) abs_r * ch - top_abs_y);
			if (ry + ch < pad_y || ry > clip[1] + clip[3])
				continue;

			int max_c = row->len < st->cols ? row->len : st->cols;
			if (!st->row_styles || max_c <= 0)
				continue;

			/* Pass 1: Resolve per-column foreground/background/decoration styles */
			for (int c = 0; c < max_c; c++) {
				const term_cell_t *cell = &row->cells[c];
				term_col_style_t *cs = &st->row_styles[c];
				if (cell->width == 0) {
					if (c > 0 && st->row_styles[c - 1].span_w == 2) {
						*cs = st->row_styles[c - 1];
						cs->span_w = 0;
					} else {
						memset(cs, 0, sizeof *cs);
					}
					continue;
				}
				int span_w = (cell->width == 2 && c + 1 < st->cols) ? 2 : 1;
				bool is_box_cur = (draw_box_cursor_bg
				                   && abs_r == cur_abs_r
				                   && c == st->cursor_c);
				bool inv = (cell->flags & 16u) != 0;

				term_resolve_color(st, cell->fg, st->fg_rgba, cs->fg);
				if (cell->bg != 0)
					term_resolve_color(st, cell->bg, st->bg_rgba, cs->bg);
				else
					memset(cs->bg, 0, sizeof cs->bg);

				if (inv) {
					float tmp[4];
					memcpy(tmp, cs->fg, sizeof tmp);
					if (cell->bg != 0) memcpy(cs->fg, cs->bg, sizeof cs->fg);
					else               memcpy(cs->fg, st->bg_rgba, sizeof cs->fg);
					memcpy(cs->bg, tmp, sizeof cs->bg);
				}
				if (is_box_cur) {
					memcpy(cs->bg, st->cursor_rgba, sizeof cs->bg);
					memcpy(cs->fg, st->bg_rgba, sizeof cs->fg);
				}
				if (cell->flags & 2u)
					cs->fg[3] *= 0.65f;

				cs->span_w = (uint8_t) span_w;
				cs->is_box_cur = is_box_cur ? 1u : 0u;
				cs->selected = term_cell_selected(has_sel, sr0, sc0, sr1, sc1, abs_r, c) ? 1u : 0u;
				cs->eff_ul = cell->ul_style ? cell->ul_style : ((cell->flags & 8u) ? 1u : 0u);
				if (cs->eff_ul > 0u) {
					if (cell->ul_color != 0) {
						term_resolve_color(st, cell->ul_color, cs->fg, cs->ul_rgba);
						if (cell->flags & 2u)
							cs->ul_rgba[3] *= 0.65f;
					} else {
						memcpy(cs->ul_rgba, cs->fg, sizeof cs->ul_rgba);
					}
				}
				cs->strike = (cell->ext_flags & 1u) ? 1u : 0u;
			}

			/* Pass 2: Coalesce contiguous row background, selection, underline & strike runs */
			for (int c = 0; c < max_c; ) {
				const float *bg = st->row_styles[c].bg;
				if (bg[3] <= 0.001f) { c++; continue; }
				int e = c + 1;
				while (e < max_c && term_rgba_eq(st->row_styles[e].bg, bg))
					e++;
				term_push_rect(&st->shape_buf, &bg_n, &st->shape_cap,
				               pad_x + (float) c * cw, ry, (float) (e - c) * cw, ch,
				               0.0f, bg, clip);
				c = e;
			}

			if (has_sel) {
				for (int c = 0; c < max_c; ) {
					if (!st->row_styles[c].selected) { c++; continue; }
					int e = c + 1;
					while (e < max_c && st->row_styles[e].selected)
						e++;
					term_push_rect(&st->shape_buf, &bg_n, &st->shape_cap,
					               pad_x + (float) c * cw, ry, (float) (e - c) * cw, ch,
					               0.0f, st->sel_rgba, clip);
					c = e;
				}
			}

			for (int c = 0; c < max_c; ) {
				uint8_t ul = st->row_styles[c].eff_ul;
				if (ul == 0u) { c++; continue; }
				const float *uc = st->row_styles[c].ul_rgba;
				int e = c + 1;
				while (e < max_c && st->row_styles[e].eff_ul == ul
				       && term_rgba_eq(st->row_styles[e].ul_rgba, uc))
					e++;
				term_emit_underline(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
				                    ul, pad_x + (float) c * cw, ry, (float) (e - c) * cw, ch,
				                    st->cell_baseline_y, st->cell_descent, scale, uc, clip);
				c = e;
			}

			for (int c = 0; c < max_c; ) {
				if (!st->row_styles[c].strike) { c++; continue; }
				const float *fc = st->row_styles[c].fg;
				int e = c + 1;
				while (e < max_c && st->row_styles[e].strike
				       && term_rgba_eq(st->row_styles[e].fg, fc))
					e++;
				float px = 1.0f / fmaxf(scale, 1.0f);
				float thick = fmaxf(px, roundf(scale) * px);
				float sy = floorf((ry + st->cell_baseline_y - st->cell_ascent * 0.34f) * scale + 0.5f) / scale;
				term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
				               pad_x + (float) c * cw, sy, (float) (e - c) * cw, thick,
				               0.0f, fc, clip);
				c = e;
			}

			/* Pass 3: 3-Channel Foreground Glyph Pipeline */
			for (int c = 0; c < max_c; ) {
				const term_cell_t *cell = &row->cells[c];
				const term_col_style_t *cs = &st->row_styles[c];
				if (cell->width == 0 || cs->span_w == 0) {
					c++;
					continue;
				}
				int span_w = (int) cs->span_w;
				float cx = pad_x + (float) c * cw;
				float cell_px_w = (float) span_w * cw;

				uint16_t cid = cell->cluster_id;
				const char *cluster_utf8 = (cid > 0 && cid <= TERM_CLUSTER_CAP && st->clusters[cid - 1][0])
					? st->clusters[cid - 1] : NULL;
				uint32_t cp = cell->ch;
				if (!cluster_utf8 && cp <= 32u) {
					c += span_w;
					continue;
				}

				/* Channel A1: Procedural vector geometry tiles */
				if (!cluster_utf8
				    && term_emit_procedural_tile(&st->shape_buf, &bg_n, &st->shape_cap,
				                                 cp, cx, ry, cell_px_w, ch, scale, cs->fg, clip)) {
					c += span_w;
					continue;
				}

				/* Channel A2: 4x4 MSAA supersampled curved Powerline pill-caps (`   ') */
				if (!cluster_utf8 && cp >= 0xE0B4u && cp <= 0xE0B7u) {
					const term_glyph_t *pgl = term_atlas_lookup_curved_pill(st, cp, attempt == 0);
					if (!pgl && attempt == 0 && st->atlas_cx == 1 && st->atlas_cy == 1) {
						atlas_overflow = true;
						break;
					}
					if (pgl)
						term_push_glyph_quad(st, &lbl_n, cx, ry, cell_px_w, ch, pgl, cs->fg, clip);
					c += span_w;
					continue;
				}

				/* Channel B: Ink-cropped cell-spanning decorative font tiles */
				if (!cluster_utf8 && term_is_font_tile_cp(cp)) {
					const term_glyph_t *tgl = term_atlas_lookup_font_tile(st, cp, scale, attempt == 0);
					if (!tgl && attempt == 0 && st->atlas_cx == 1 && st->atlas_cy == 1) {
						atlas_overflow = true;
						break;
					}
					if (tgl)
						term_push_glyph_quad(st, &lbl_n, cx, ry, cell_px_w, ch, tgl, cs->fg, clip);
					c += span_w;
					continue;
				}

				/* Channel C: Typographic baseline text & multi-cell coding ligature runs */
				uint32_t tflags = 0;
				if (cell->flags & 1u) tflags |= EGFX_TEXT_BOLD;
				if (cell->flags & 4u) tflags |= EGFX_TEXT_ITALIC;

				char lig_utf8[8];
				int run_cols = span_w;
				const char *run_str = cluster_utf8;

				if (!cluster_utf8 && span_w == 1 && !cs->is_box_cur && term_is_ligature_op(cp)) {
					int k = 1;
					bool all_same = true;
					lig_utf8[0] = (char) cp;
					while (k < 4 && (c + k) < max_c) {
						const term_cell_t *nc = &row->cells[c + k];
						const term_col_style_t *ncs = &st->row_styles[c + k];
						if (nc->cluster_id != 0 || ncs->span_w != 1 || ncs->is_box_cur
						    || !term_is_ligature_op(nc->ch)
						    || ((nc->flags & 5u) != (cell->flags & 5u))
						    || !term_rgba_eq(ncs->fg, cs->fg))
							break;
						if (nc->ch != cp)
							all_same = false;
						lig_utf8[k] = (char) nc->ch;
						k++;
					}
					/* Skip long repeated rule lines (`----', `===='); shape 2..4 char operators. */
					if (k >= 2 && !(all_same && k > 3 && (cp == '-' || cp == '~' || cp == '.'))) {
						/* Check if a longer repeated rule continues past column c+k */
						bool part_of_long_rule = all_same
							&& (c + k < max_c && row->cells[c + k].ch == cp);
						if (!part_of_long_rule) {
							lig_utf8[k] = '\0';
							run_str = lig_utf8;
							run_cols = k;
						}
					}
				}

				float slot_px_w = (float) run_cols * cw;
				const term_glyph_t *gl = run_str
					? term_atlas_lookup_utf8(st, run_str, tflags, scale, attempt == 0)
					: term_atlas_lookup(st, cp, tflags, scale, attempt == 0);
				if (!gl) {
					if (attempt == 0 && st->atlas_cx == 1 && st->atlas_cy == 1) {
						atlas_overflow = true;
						break;
					}
					c += run_cols;
					continue;
				}

				float gw = (float) gl->phys_w / scale;
				float gh = (float) gl->phys_h / scale;
				float g_base = gl->baseline_from_top_px / scale;
				float g_left = gl->left_origin_px / scale;
				float g_adv  = gl->advance_px / scale;
				float draw_scale = 1.0f;
				float ink_adv = fmaxf(g_adv, gw - (4.0f / scale));
				if (ink_adv > slot_px_w * 1.08f && ink_adv > 1.0f)
					draw_scale = fminf(draw_scale, (slot_px_w * 1.02f) / ink_adv);
				float ink_h = fmaxf(1.0f, gh - (4.0f / scale));
				if (ink_h > ch * 1.08f)
					draw_scale = fminf(draw_scale, ch / ink_h);
				float dw = gw * draw_scale;
				float dh = gh * draw_scale;
				float gx, gy;
				if (g_base > 0.5f && g_adv > 0.1f) {
					float d_base = g_base * draw_scale;
					float d_left = g_left * draw_scale;
					float d_adv  = g_adv  * draw_scale;
					gx = cx + (slot_px_w - d_adv) * 0.5f - d_left;
					gy = ry + st->cell_baseline_y - d_base;
					if (gl->is_color && (gy < ry - 1.0f || gy + dh > ry + ch + 1.0f))
						gy = ry + (ch - dh) * 0.5f;
				} else {
					gx = cx + (slot_px_w - dw) * 0.5f;
					gy = ry + (ch - dh) * 0.5f;
				}
				gx = floorf(gx * scale + 0.5f) / scale;
				gy = floorf(gy * scale + 0.5f) / scale;
				term_push_glyph_quad(st, &lbl_n, gx, gy, dw, dh, gl, cs->fg, clip);
				c += run_cols;
			}
			if (atlas_overflow)
				break;
		}
		if (atlas_overflow)
			continue;

		/* Active Terminal Cursor + Live OS IME Preedit Overlay */
		float cur_x = pad_x + (float) st->cursor_c * cw;
		float cur_y = pad_y + ((float) cur_abs_r * ch - top_abs_y);
		float cur_cell_w = cw;
		{
			const term_row_t *crow = term_abs_row_locked(st, cur_abs_r);
			if (crow && st->cursor_c >= 0 && st->cursor_c < crow->len
			    && crow->cells[st->cursor_c].width == 2)
				cur_cell_w = cw * 2.0f;
		}
		st->ime_rect[0] = cur_x;
		st->ime_rect[1] = fmaxf(pad_y, fminf(vp_h - ch, cur_y));
		st->ime_rect[2] = cur_cell_w;
		st->ime_rect[3] = ch;

		if (st->preedit[0] && cur_y + ch >= pad_y && cur_y <= clip[1] + clip[3]) {
			/* Render underlined Pinyin / CJK preedit inline at cursor */
			float px = cur_x;
			const char *p = st->preedit;
			while (*p) {
				uint8_t b = (uint8_t) *p;
				uint32_t cp = 0;
				int clen = 1;
				if ((b & 0x80u) == 0) { cp = b; clen = 1; }
				else if ((b & 0xE0u) == 0xC0u && p[1]) {
					cp = ((uint32_t) (b & 0x1Fu) << 6) | ((uint32_t) p[1] & 0x3Fu);
					clen = 2;
				} else if ((b & 0xF0u) == 0xE0u && p[1] && p[2]) {
					cp = ((uint32_t) (b & 0x0Fu) << 12)
					   | (((uint32_t) p[1] & 0x3Fu) << 6)
					   | ((uint32_t) p[2] & 0x3Fu);
					clen = 3;
				} else if ((b & 0xF8u) == 0xF0u && p[1] && p[2] && p[3]) {
					cp = ((uint32_t) (b & 0x07u) << 18)
					   | (((uint32_t) p[1] & 0x3Fu) << 12)
					   | (((uint32_t) p[2] & 0x3Fu) << 6)
					   | ((uint32_t) p[3] & 0x3Fu);
					clen = 4;
				} else {
					cp = '?'; clen = 1;
				}
				p += clen;
				float adv = (cp >= 0x2E80u) ? (cw * 2.0f) : cw;
				term_push_rect(&st->shape_buf, &bg_n, &st->shape_cap,
				               px, cur_y, adv, ch, 0.0f, st->bg_rgba, clip);
				term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
				               px, cur_y + ch - 2.0f, adv - 1.0f, 2.0f, 0.0f, st->accent_rgba, clip);
				if (cp > 32u) {
					const term_glyph_t *gl = term_atlas_lookup(st, cp, 0, scale, false);
					if (gl) {
						float gw = (float) gl->phys_w / scale;
						float gh = (float) gl->phys_h / scale;
						float g_base = gl->baseline_from_top_px / scale;
						float g_left = gl->left_origin_px / scale;
						float g_adv  = gl->advance_px / scale;
						float gx = (g_base > 0.5f && g_adv > 0.1f)
							? (px + (adv - g_adv) * 0.5f - g_left)
							: (px + (adv - gw) * 0.5f);
						float gy = (g_base > 0.5f && g_adv > 0.1f)
							? (cur_y + st->cell_baseline_y - g_base)
							: (cur_y + (ch - gh) * 0.5f);
						term_push_glyph_quad(st, &lbl_n,
						                     floorf(gx * scale + 0.5f) / scale,
						                     floorf(gy * scale + 0.5f) / scale,
						                     gw, gh, gl, st->fg_rgba, clip);
					}
				}
				px += adv;
			}
			st->ime_rect[0] = cur_x;
		} else if (st->cursor_visible && cur_y + ch >= pad_y && cur_y <= clip[1] + clip[3]) {
			if (st->focused) {
				if (st->cursor_style == 0) {
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y + 1.0f, 2.0f, ch - 2.0f, 0.5f, st->cursor_rgba, clip);
				} else if (st->cursor_style == 2) {
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y + ch - 2.5f, cur_cell_w, 2.0f, 0.5f, st->cursor_rgba, clip);
				} else {
					const term_row_t *crow = term_abs_row_locked(st, cur_abs_r);
					if (!crow || st->cursor_c >= crow->len)
						term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
						               cur_x, cur_y, cur_cell_w, ch, 0.0f, st->cursor_rgba, clip);
				}
			} else {
				float dim_c[4] = { st->cursor_rgba[0], st->cursor_rgba[1], st->cursor_rgba[2], 0.45f };
				float px1 = 1.0f / fmaxf(scale, 1.0f);
				if (st->cursor_style == 0) {
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y + 1.0f, 1.5f, ch - 2.0f, 0.5f, dim_c, clip);
				} else if (st->cursor_style == 2) {
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y + ch - 2.0f, cur_cell_w, 1.5f, 0.0f, dim_c, clip);
				} else {
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y, cur_cell_w, px1, 0.0f, dim_c, clip);
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y + ch - px1, cur_cell_w, px1, 0.0f, dim_c, clip);
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x, cur_y, px1, ch, 0.0f, dim_c, clip);
					term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
					               cur_x + cur_cell_w - px1, cur_y, px1, ch, 0.0f, dim_c, clip);
				}
			}
		}

		/* Calm auto-visible scrollbar thumb when scrolled up into history */
		double now = (st->host && st->host->now_sec) ? st->host->now_sec() : 0.0;
		if (!st->alt_screen && sb_n > 0 && (st->scroll_px > 0.5f || (now - st->last_scroll_sec) < 1.2)) {
			float total_h = (float) (sb_n + st->rows) * ch;
			float view_h = (float) st->rows * ch;
			float thumb_h = fmaxf(24.0f, (view_h / total_h) * view_h);
			float frac = 1.0f - (st->scroll_px / max_scroll);
			float thumb_y = pad_y + frac * (view_h - thumb_h);
			float sb_col[4] = { st->fg_rgba[0], st->fg_rgba[1], st->fg_rgba[2], 0.26f };
			term_push_rect(&st->ov_shape_buf, &ov_n, &st->ov_shape_cap,
			               vp_w - 6.0f, thumb_y, 4.0f, thumb_h, 2.0f, sb_col, NULL);
		}
		break;
	}

	int total_shapes = bg_n + ov_n;
	if (total_shapes > st->shape_cap) {
		int nc = total_shapes + 64;
		float *nb = realloc(st->shape_buf, (size_t) nc * 36u * sizeof(float));
		if (nb) { st->shape_buf = nb; st->shape_cap = nc; }
	}
	if (ov_n > 0 && bg_n + ov_n <= st->shape_cap) {
		memcpy(st->shape_buf + (size_t) bg_n * 36u,
		       st->ov_shape_buf,
		       (size_t) ov_n * 36u * sizeof(float));
	}

	egfx_gpu_2d_upload_shapes(st->gpu, st->shape_buf, (bg_n + ov_n <= st->shape_cap) ? (bg_n + ov_n) : bg_n);
	egfx_gpu_2d_reserve_labels(st->gpu, lbl_n);

	float clear_c[4];
	memcpy(clear_c, st->bg_rgba, sizeof clear_c);
	st->rendered_gen = st->content_gen;
	egfx_pmutex_unlock(&st->mu);

	if (resize_r > 0 && resize_c > 0)
		term_send_pty_resize(st, resize_r, resize_c);

	bool offscreen = (grab_dst != NULL);
	if (!egfx_gpu_2d_begin_frame(st->gpu, phys_w, phys_h, clear_c, offscreen))
		return false;
	if (bg_n > 0)
		egfx_gpu_2d_draw_shapes(st->gpu, phys_w, phys_h, scale, 0, bg_n);
	if (lbl_n > 0)
		egfx_gpu_2d_draw_labels(st->gpu, phys_w, phys_h, scale, st->label_buf, lbl_n);
	if (ov_n > 0)
		egfx_gpu_2d_draw_shapes(st->gpu, phys_w, phys_h, scale, bg_n, ov_n);
	return egfx_gpu_2d_end_frame(st->gpu, grab_dst, grab_w, grab_h);
}

/* -------------------------------------------------------------------------
   Input Routing (VT100 / xterm Key Encoder, IME, Wheel, Mouse Selection)
   ------------------------------------------------------------------------- */

static int
term_format_mouse_packet (int cb, int col_1, int row_1, bool release, bool sgr, char out[32])
{
	if (col_1 < 1) col_1 = 1;
	if (row_1 < 1) row_1 = 1;
	if (sgr)
		return snprintf(out, 32, "\x1b[<%d;%d;%d%c", cb, col_1, row_1, release ? 'm' : 'M');
	if (col_1 > 223 || row_1 > 223)
		return 0;
	int x10_cb = release ? ((cb & ~3) | 3) : cb;
	out[0] = '\x1b';
	out[1] = '[';
	out[2] = 'M';
	out[3] = (char) (32 + (x10_cb & 0xFF));
	out[4] = (char) (32 + col_1);
	out[5] = (char) (32 + row_1);
	return 6;
}

static int
term_mouse_mod_bits (uint32_t m)
{
	return ((m & EGFX_MOD_SHIFT) ? 4 : 0)
	     | ((m & EGFX_MOD_ALT)   ? 8 : 0)
	     | ((m & EGFX_MOD_CTRL)  ? 16 : 0);
}

static int
term_encode_vt_key (const egfx_input_event_t *ev, bool app_cursor, char out[32])
{
	uint32_t k = ev->code;
	uint32_t m = ev->modifiers;
	bool sh   = (m & EGFX_MOD_SHIFT) != 0;
	bool ctrl = (m & EGFX_MOD_CTRL)  != 0;
	bool alt  = (m & EGFX_MOD_ALT)   != 0;

	/* Modified arrow / nav CSI 1;{mod}X */
	int mod_param = 1 + (sh ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
	char arrow_ch = 0;
	if (k == EGFX_KEY_UP)    arrow_ch = 'A';
	if (k == EGFX_KEY_DOWN)  arrow_ch = 'B';
	if (k == EGFX_KEY_RIGHT) arrow_ch = 'C';
	if (k == EGFX_KEY_LEFT)  arrow_ch = 'D';
	if (k == EGFX_KEY_HOME)  arrow_ch = 'H';
	if (k == EGFX_KEY_END)   arrow_ch = 'F';
	if (arrow_ch) {
		if (mod_param > 1)
			return snprintf(out, 32, "\x1b[1;%d%c", mod_param, arrow_ch);
		if (app_cursor)
			return snprintf(out, 32, "\x1bO%c", arrow_ch);
		return snprintf(out, 32, "\x1b[%c", arrow_ch);
	}

	if (k == EGFX_KEY_ENTER) {
		if (alt) { out[0] = '\x1b'; out[1] = '\r'; return 2; }
		out[0] = '\r'; return 1;
	}
	if (k == EGFX_KEY_BACKSPACE) {
		if (alt) { out[0] = '\x1b'; out[1] = '\x7f'; return 2; }
		out[0] = '\x7f'; return 1;
	}
	if (k == EGFX_KEY_TAB) {
		if (sh) return snprintf(out, 32, "\x1b[Z");
		out[0] = '\t'; return 1;
	}
	if (k == EGFX_KEY_ESCAPE) { out[0] = '\x1b'; return 1; }
	if (k == EGFX_KEY_DELETE) return snprintf(out, 32, "\x1b[3~");
	if (k == EGFX_KEY_INSERT) return snprintf(out, 32, "\x1b[2~");
	if (k == EGFX_KEY_PAGEUP) return snprintf(out, 32, "\x1b[5~");
	if (k == EGFX_KEY_PAGEDOWN) return snprintf(out, 32, "\x1b[6~");
	if (k >= EGFX_KEY_F1 && k <= EGFX_KEY_F4)
		return snprintf(out, 32, "\x1bO%c", (int) ('P' + (k - EGFX_KEY_F1)));
	if (k == EGFX_KEY_F5)  return snprintf(out, 32, "\x1b[15~");
	if (k == EGFX_KEY_F6)  return snprintf(out, 32, "\x1b[17~");
	if (k == EGFX_KEY_F7)  return snprintf(out, 32, "\x1b[18~");
	if (k == EGFX_KEY_F8)  return snprintf(out, 32, "\x1b[19~");
	if (k == EGFX_KEY_F9)  return snprintf(out, 32, "\x1b[20~");
	if (k == EGFX_KEY_F10) return snprintf(out, 32, "\x1b[21~");
	if (k == EGFX_KEY_F11) return snprintf(out, 32, "\x1b[23~");
	if (k == EGFX_KEY_F12) return snprintf(out, 32, "\x1b[24~");

	if (ctrl) {
		if (k >= EGFX_KEY_A && k <= EGFX_KEY_Z) {
			uint8_t cc = (uint8_t) (1u + (k - EGFX_KEY_A));
			if (alt) { out[0] = '\x1b'; out[1] = (char) cc; return 2; }
			out[0] = (char) cc;
			return 1;
		}
		if (k == EGFX_KEY_SPACE)     { out[0] = '\x00'; return 1; }
		if (k == EGFX_KEY_LBRACKET)  { out[0] = '\x1b'; return 1; }
		if (k == EGFX_KEY_BACKSLASH) { out[0] = '\x1c'; return 1; }
		if (k == EGFX_KEY_RBRACKET)  { out[0] = '\x1d'; return 1; }
		if (k == EGFX_KEY_SLASH || k == EGFX_KEY_MINUS) { out[0] = '\x1f'; return 1; }
	}

	if (ev->key_utf8[0]) {
		size_t kl = strlen(ev->key_utf8);
		if (alt && kl + 2 < 32) {
			out[0] = '\x1b';
			memcpy(out + 1, ev->key_utf8, kl);
			return (int) (kl + 1);
		}
		if (kl < 32) {
			memcpy(out, ev->key_utf8, kl);
			return (int) kl;
		}
	}
	return 0;
}

static void
term_xy_to_cell_locked (const term_state_t *st, double x, double y, int *out_abs_r, int *out_c)
{
	float sc = st->vp_scale > 0.25f ? st->vp_scale : 1.0f;
	float pad_x = st->pad_phys_x > 0 ? ((float) st->pad_phys_x / sc) : TERM_PAD_X;
	float pad_y = st->pad_phys_y > 0 ? ((float) st->pad_phys_y / sc) : TERM_PAD_Y;
	int sb_n = st->alt_screen ? 0 : st->sb_count;
	float scroll_q = floorf(st->scroll_px * sc + 0.5f) / sc;
	float bottom_abs_y = (float) (sb_n + st->rows) * st->cell_h - scroll_q;
	float top_abs_y = bottom_abs_y - (float) st->rows * st->cell_h;
	float rel_x = (float) x - pad_x;
	float abs_y = top_abs_y + ((float) y - pad_y);
	int c = (int) floorf(rel_x / st->cell_w);
	int r = (int) floorf(abs_y / st->cell_h);
	if (c < 0) c = 0;
	if (c >= st->cols) c = st->cols - 1;
	if (r < 0) r = 0;
	if (r >= sb_n + st->rows) r = sb_n + st->rows - 1;
	*out_abs_r = r;
	*out_c = c;
}

static void
term_on_input (void *user, const egfx_input_event_t *ev)
{
	term_state_t *st = (term_state_t *) user;
	if (!st || !ev)
		return;

	bool need_redraw = false;
	char *emit_sel = NULL;
	const char *emit_kind = NULL;

	switch (ev->type) {
	case EGFX_EV_FOCUS_IN:
	case EGFX_EV_FOCUS_OUT:
		egfx_pmutex_lock(&st->mu);
		st->focused = (ev->type == EGFX_EV_FOCUS_IN);
		if (!st->focused)
			st->preedit[0] = '\0';
		st->content_gen++;
		need_redraw = true;
		egfx_pmutex_unlock(&st->mu);
		break;

	case EGFX_EV_IME_PREEDIT:
		egfx_pmutex_lock(&st->mu);
		if (ev->code == 0) {
			st->preedit[0] = '\0';
		} else if (ev->code == 1) {
			snprintf(st->preedit, sizeof st->preedit, "%s", ev->key_utf8);
		} else {
			size_t cur = strlen(st->preedit);
			size_t add = strlen(ev->key_utf8);
			if (cur + add + 1 < sizeof st->preedit) {
				memcpy(st->preedit + cur, ev->key_utf8, add + 1);
			}
		}
		st->content_gen++;
		need_redraw = true;
		egfx_pmutex_unlock(&st->mu);
		break;

	case EGFX_EV_TEXT_INPUT: {
		bool bp = false;
		egfx_pmutex_lock(&st->mu);
		st->preedit[0] = '\0';
		if (st->scroll_px > 0.0f) {
			st->scroll_px = 0.0f;
			st->content_gen++;
			need_redraw = true;
		}
		if (st->has_selection) {
			st->has_selection = false;
			st->content_gen++;
			need_redraw = true;
		}
		bp = st->bracketed_paste;
		egfx_pmutex_unlock(&st->mu);

		size_t kl = strlen(ev->key_utf8);
		if (kl > 0) {
			if (bp && ev->code != 0) {
				char buf[64];
				size_t pos = 0;
				if (ev->code == 1 || ev->code == 3) {
					memcpy(buf + pos, "\x1b[200~", 6);
					pos += 6;
				}
				memcpy(buf + pos, ev->key_utf8, kl);
				pos += kl;
				if (ev->code == 2 || ev->code == 3) {
					memcpy(buf + pos, "\x1b[201~", 6);
					pos += 6;
				}
				term_send_pty_bytes(st, (const uint8_t *) buf, pos);
			} else {
				term_send_pty_bytes(st, (const uint8_t *) ev->key_utf8, kl);
			}
		}
		break;
	}

	case EGFX_EV_KEY_DOWN: {
		uint32_t k = ev->code;
		uint32_t m = ev->modifiers;

		/* Cmd+C (or Emacs M-w while a selection is active) copies selection; Cmd+A selects all */
		if ((m == EGFX_MOD_SUPER && k == EGFX_KEY_C)
		    || (m == EGFX_MOD_ALT && k == EGFX_KEY_W && st->has_selection)) {
			egfx_pmutex_lock(&st->mu);
			emit_sel = term_extract_selection_locked(st);
			emit_kind = "term-copy";
			if (m == EGFX_MOD_ALT) {
				st->has_selection = false;
				st->content_gen++;
				need_redraw = true;
			}
			egfx_pmutex_unlock(&st->mu);
			break;
		}
		if (m == EGFX_MOD_SUPER && k == EGFX_KEY_A) {
			egfx_pmutex_lock(&st->mu);
			st->has_selection = true;
			st->sel_anchor_row = 0;
			st->sel_anchor_col = 0;
			st->sel_end_row = (st->alt_screen ? 0 : st->sb_count) + st->rows - 1;
			st->sel_end_col = st->cols - 1;
			emit_sel = term_extract_selection_locked(st);
			emit_kind = "term-selection";
			st->content_gen++;
			need_redraw = true;
			egfx_pmutex_unlock(&st->mu);
			break;
		}
		/* Shift+PageUp / Shift+PageDown / Shift+End scroll history */
		if ((m & EGFX_MOD_SHIFT) && (k == EGFX_KEY_PAGEUP || k == EGFX_KEY_PAGEDOWN || k == EGFX_KEY_END)) {
			egfx_pmutex_lock(&st->mu);
			if (!st->alt_screen) {
				float page = (float) (st->rows > 2 ? st->rows - 2 : 1) * st->cell_h;
				float max_s = (float) st->sb_count * st->cell_h;
				if (k == EGFX_KEY_PAGEUP)
					st->scroll_px = fminf(max_s, st->scroll_px + page);
				else if (k == EGFX_KEY_PAGEDOWN)
					st->scroll_px = fmaxf(0.0f, st->scroll_px - page);
				else
					st->scroll_px = 0.0f;
				st->last_scroll_sec = (st->host && st->host->now_sec) ? st->host->now_sec() : 0.0;
				st->content_gen++;
				need_redraw = true;
			}
			egfx_pmutex_unlock(&st->mu);
			break;
		}

		bool app_cur = false;
		egfx_pmutex_lock(&st->mu);
		app_cur = st->app_cursor;
		egfx_pmutex_unlock(&st->mu);

		char seq[32];
		int n = term_encode_vt_key(ev, app_cur, seq);
		if (n > 0) {
			egfx_pmutex_lock(&st->mu);
			if (st->scroll_px > 0.0f) {
				st->scroll_px = 0.0f;
				st->content_gen++;
				need_redraw = true;
			}
			if (st->has_selection) {
				st->has_selection = false;
				st->content_gen++;
				need_redraw = true;
			}
			egfx_pmutex_unlock(&st->mu);
			term_send_pty_bytes(st, (const uint8_t *) seq, (size_t) n);
		}
		break;
	}

	case EGFX_EV_WHEEL: {
		bool is_alt = false, app_cur = false, use_mouse = false, sgr = false;
		int wheel_steps = 0, col_1 = 1, row_1 = 1;
		egfx_pmutex_lock(&st->mu);
		is_alt = st->alt_screen;
		app_cur = st->app_cursor;
		use_mouse = (st->mouse_mode > 0u && !(ev->modifiers & EGFX_MOD_SHIFT));
		sgr = st->mouse_sgr;
		if (use_mouse) {
			int ar, c;
			term_xy_to_cell_locked(st, ev->x, ev->y, &ar, &c);
			int sb_n = st->alt_screen ? 0 : st->sb_count;
			int vr = ar - sb_n;
			if (vr < 0) vr = 0;
			if (vr >= st->rows) vr = st->rows - 1;
			if (c < 0) c = 0;
			if (c >= st->cols) c = st->cols - 1;
			col_1 = c + 1;
			row_1 = vr + 1;
			float lines = (ev->code == 1u) ? ((float) ev->dy / st->cell_h) : ((float) ev->dy * 3.0f);
			wheel_steps = (int) roundf(lines);
			if (wheel_steps == 0 && fabsf((float) ev->dy) > 0.05f)
				wheel_steps = (ev->dy > 0.0) ? 1 : -1;
		} else if (!is_alt) {
			float delta = (ev->code == 1u)
				? (float) ev->dy
				: (float) ev->dy * st->cell_h * 3.0f;
			float max_s = (float) st->sb_count * st->cell_h;
			float next = fmaxf(0.0f, fminf(max_s, st->scroll_px + delta));
			if (fabsf(next - st->scroll_px) > 0.1f) {
				st->scroll_px = next;
				st->last_scroll_sec = (st->host && st->host->now_sec) ? st->host->now_sec() : 0.0;
				st->content_gen++;
				need_redraw = true;
			}
		} else {
			float lines = (ev->code == 1u) ? ((float) ev->dy / st->cell_h) : ((float) ev->dy * 3.0f);
			wheel_steps = (int) roundf(lines);
		}
		egfx_pmutex_unlock(&st->mu);

		if (use_mouse && wheel_steps != 0) {
			int cb = ((wheel_steps > 0) ? 64 : 65) | term_mouse_mod_bits(ev->modifiers);
			char pkt[32];
			int pn = term_format_mouse_packet(cb, col_1, row_1, false, sgr, pkt);
			int cnt = abs(wheel_steps);
			if (cnt > 5) cnt = 5;
			for (int i = 0; i < cnt && pn > 0; i++)
				term_send_pty_bytes(st, (const uint8_t *) pkt, (size_t) pn);
		} else if (is_alt && wheel_steps != 0) {
			const char *kseq = (wheel_steps > 0)
				? (app_cur ? "\x1bOA" : "\x1b[A")
				: (app_cur ? "\x1bOB" : "\x1b[B");
			int cnt = abs(wheel_steps);
			if (cnt > 5) cnt = 5;
			for (int i = 0; i < cnt; i++)
				term_send_pty_bytes(st, (const uint8_t *) kseq, 3);
		}
		break;
	}

	case EGFX_EV_POINTER_DOWN: {
		char mpkt[32];
		int mpkt_n = 0;
		egfx_pmutex_lock(&st->mu);
		int ar, c;
		term_xy_to_cell_locked(st, ev->x, ev->y, &ar, &c);
		if (st->mouse_mode > 0u
		    && ev->code >= 1u && ev->code <= 3u
		    && !(ev->modifiers & (EGFX_MOD_SHIFT | EGFX_MOD_SUPER))) {
			int sb_n = st->alt_screen ? 0 : st->sb_count;
			int vr = ar - sb_n;
			if (vr < 0) vr = 0;
			if (vr >= st->rows) vr = st->rows - 1;
			if (c < 0) c = 0;
			if (c >= st->cols) c = st->cols - 1;
			st->mouse_btn_down = (uint8_t) ev->code;
			st->last_mouse_col = c + 1;
			st->last_mouse_row = vr + 1;
			int cb = ((int) ev->code - 1) | term_mouse_mod_bits(ev->modifiers);
			mpkt_n = term_format_mouse_packet(cb, c + 1, vr + 1, false, st->mouse_sgr, mpkt);
		} else if (ev->code == 1u) {
			if ((ev->modifiers & (EGFX_MOD_SUPER | EGFX_MOD_CTRL)) != 0) {
				int c0, c1;
				term_word_bounds_locked(st, ar, c, &c0, &c1);
				emit_sel = term_extract_range_locked(st, ar, c0, ar, c1);
				emit_kind = "term-open-link";
			} else if (ev->clicks >= 3) {
				st->has_selection = true;
				st->dragging_selection = false;
				st->sel_anchor_row = ar;
				st->sel_anchor_col = 0;
				st->sel_end_row = ar;
				st->sel_end_col = st->cols - 1;
				emit_sel = term_extract_selection_locked(st);
				emit_kind = "term-selection";
				st->content_gen++;
				need_redraw = true;
			} else if (ev->clicks == 2) {
				int c0, c1;
				term_word_bounds_locked(st, ar, c, &c0, &c1);
				st->has_selection = true;
				st->dragging_selection = false;
				st->sel_anchor_row = ar;
				st->sel_anchor_col = c0;
				st->sel_end_row = ar;
				st->sel_end_col = c1;
				emit_sel = term_extract_selection_locked(st);
				emit_kind = "term-selection";
				st->content_gen++;
				need_redraw = true;
			} else {
				st->dragging_selection = true;
				st->has_selection = false;
				st->sel_anchor_row = ar;
				st->sel_anchor_col = c;
				st->sel_end_row = ar;
				st->sel_end_col = c;
				st->content_gen++;
				need_redraw = true;
			}
		}
		egfx_pmutex_unlock(&st->mu);
		if (mpkt_n > 0)
			term_send_pty_bytes(st, (const uint8_t *) mpkt, (size_t) mpkt_n);
		break;
	}

	case EGFX_EV_POINTER_MOVE: {
		char mpkt[32];
		int mpkt_n = 0;
		egfx_pmutex_lock(&st->mu);
		if (st->mouse_mode >= 2u && !(ev->modifiers & EGFX_MOD_SHIFT)
		    && (st->mouse_btn_down > 0u || st->mouse_mode == 3u)) {
			int ar, c;
			term_xy_to_cell_locked(st, ev->x, ev->y, &ar, &c);
			int sb_n = st->alt_screen ? 0 : st->sb_count;
			int vr = ar - sb_n;
			if (vr < 0) vr = 0;
			if (vr >= st->rows) vr = st->rows - 1;
			if (c < 0) c = 0;
			if (c >= st->cols) c = st->cols - 1;
			int col_1 = c + 1, row_1 = vr + 1;
			if (col_1 != st->last_mouse_col || row_1 != st->last_mouse_row) {
				st->last_mouse_col = col_1;
				st->last_mouse_row = row_1;
				int base_btn = (st->mouse_btn_down >= 1u && st->mouse_btn_down <= 3u)
					? ((int) st->mouse_btn_down - 1) : 3;
				int cb = base_btn | 32 | term_mouse_mod_bits(ev->modifiers);
				mpkt_n = term_format_mouse_packet(cb, col_1, row_1, false, st->mouse_sgr, mpkt);
			}
		} else if (ev->code == 1u && st->dragging_selection) {
			int ar, c;
			term_xy_to_cell_locked(st, ev->x, ev->y, &ar, &c);
			if (ar != st->sel_end_row || c != st->sel_end_col || !st->has_selection) {
				st->sel_end_row = ar;
				st->sel_end_col = c;
				st->has_selection = (ar != st->sel_anchor_row || c != st->sel_anchor_col);
				st->content_gen++;
				need_redraw = true;
			}
		}
		egfx_pmutex_unlock(&st->mu);
		if (mpkt_n > 0)
			term_send_pty_bytes(st, (const uint8_t *) mpkt, (size_t) mpkt_n);
		break;
	}

	case EGFX_EV_POINTER_UP: {
		char mpkt[32];
		int mpkt_n = 0;
		egfx_pmutex_lock(&st->mu);
		if (st->mouse_btn_down > 0u) {
			int ar, c;
			term_xy_to_cell_locked(st, ev->x, ev->y, &ar, &c);
			int sb_n = st->alt_screen ? 0 : st->sb_count;
			int vr = ar - sb_n;
			if (vr < 0) vr = 0;
			if (vr >= st->rows) vr = st->rows - 1;
			if (c < 0) c = 0;
			if (c >= st->cols) c = st->cols - 1;
			int cb = ((int) st->mouse_btn_down - 1) | term_mouse_mod_bits(ev->modifiers);
			st->mouse_btn_down = 0u;
			mpkt_n = term_format_mouse_packet(cb, c + 1, vr + 1, true, st->mouse_sgr, mpkt);
		} else if (ev->code == 1u && st->dragging_selection) {
			st->dragging_selection = false;
			if (st->has_selection) {
				emit_sel = term_extract_selection_locked(st);
				emit_kind = "term-selection";
			}
		}
		egfx_pmutex_unlock(&st->mu);
		if (mpkt_n > 0)
			term_send_pty_bytes(st, (const uint8_t *) mpkt, (size_t) mpkt_n);
		break;
	}

	default:
		break;
	}

	if (need_redraw && st->host && st->host->request_redraw)
		st->host->request_redraw(st->surf);
	if (emit_sel && emit_kind && st->host && st->host->emit_event) {
		if (emit_sel[0]) {
			egfx_kv_t kv;
			kv.key = "text";
			kv.value.kind = EGFX_VAL_STRING;
			kv.value.owned = false;
			kv.value.as.str.ptr = emit_sel;
			kv.value.as.str.len = strlen(emit_sel);
			st->host->emit_event(st->surf, emit_kind, &kv, 1);
		}
		free(emit_sel);
	} else {
		free(emit_sel);
	}
}

/* -------------------------------------------------------------------------
   Vtable Lifecycle & Programmatic `call' Entrypoints
   ------------------------------------------------------------------------- */

static void *
term_create (egfx_surface_t *surf, const egfx_host_api_t *host,
             const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) init_args;
	if (!gpu)
		return NULL;
	term_state_t *st = calloc(1, sizeof *st);
	if (!st)
		return NULL;
	st->surf = surf;
	st->host = host;
	st->sock_fd = TERM_INVALID_SOCK;
	egfx_pmutex_init(&st->mu);
	egfx_pmutex_init(&st->io_mu);
	atomic_init(&st->stop_io, 0);
	atomic_init(&st->io_session_epoch, 0);

	st->gpu = egfx_gpu_2d_create(gpu);
	if (!st->gpu) {
		egfx_pmutex_destroy(&st->io_mu);
		egfx_pmutex_destroy(&st->mu);
		free(st);
		return NULL;
	}

	snprintf(st->font_family, sizeof st->font_family, "monospace");
	st->font_size = 13.5f;
	st->cell_phys_w = 16;
	st->cell_phys_h = 36;
	st->pad_phys_x = 20;
	st->pad_phys_y = 16;
	st->cell_w = 8.0f;
	st->cell_h = 18.0f;
	st->vp_scale = 2.0f;
	st->atlas_cx = 1;
	st->atlas_cy = 1;
	st->cursor_visible = true;
	st->alive = true;

	term_set_rgba_hex(st->bg_rgba, 0x1D2026u, 1.0f);
	term_set_rgba_hex(st->fg_rgba, 0xE6EDF3u, 1.0f);
	term_set_rgba_hex(st->accent_rgba, 0x5B8AF5u, 1.0f);
	term_set_rgba_hex(st->cursor_rgba, 0x5B8AF5u, 1.0f);
	term_set_rgba_hex(st->sel_rgba, 0x5B8AF5u, 0.30f);
	term_init_palette(st, true);
	term_grid_resize_locked(st, 28, 100);
	st->ime_rect[0] = TERM_PAD_X;
	st->ime_rect[1] = TERM_PAD_Y;
	st->ime_rect[2] = st->cell_w;
	st->ime_rect[3] = st->cell_h;
	st->content_gen = 1;
	return st;
}

static void
term_resize (void *user, int phys_w, int phys_h, double scale)
{
	term_state_t *st = (term_state_t *) user;
	if (!st)
		return;
	if (st->gpu)
		egfx_gpu_2d_resize(st->gpu, phys_w, phys_h);
	egfx_pmutex_lock(&st->mu);
	st->vp_phys_w = phys_w;
	st->vp_phys_h = phys_h;
	st->vp_scale = scale > 0.1 ? (float) scale : 1.0f;
	st->content_gen++;
	egfx_pmutex_unlock(&st->mu);
}

static bool
term_needs_redraw (void *user)
{
	term_state_t *st = (term_state_t *) user;
	if (!st) return false;
	egfx_pmutex_lock(&st->mu);
	bool dirty = (st->content_gen != st->rendered_gen);
	egfx_pmutex_unlock(&st->mu);
	return dirty;
}

static bool
term_render (void *user, int phys_w, int phys_h, bool visible)
{
	term_state_t *st = (term_state_t *) user;
	if (!st || !visible)
		return false;
	return term_render_internal(st, phys_w, phys_h, NULL, 0, 0);
}

static bool
term_grab_rgba (void *user, int w, int h, uint8_t *dst_rgba)
{
	term_state_t *st = (term_state_t *) user;
	if (!st || !dst_rgba || w <= 0 || h <= 0)
		return false;
	return term_render_internal(st, w, h, dst_rgba, w, h);
}

static void
term_destroy (void *user)
{
	term_state_t *st = (term_state_t *) user;
	if (!st)
		return;
	atomic_store_explicit(&st->stop_io, 1, memory_order_release);
	egfx_pmutex_lock(&st->io_mu);
	if (st->sock_fd != TERM_INVALID_SOCK) {
		term_close_sock_raw(st->sock_fd);
		st->sock_fd = TERM_INVALID_SOCK;
	}
	egfx_pmutex_unlock(&st->io_mu);

	if (st->io_thread_started) {
#ifdef _WIN32
		WaitForSingleObject(st->io_thread, INFINITE);
		CloseHandle(st->io_thread);
#else
		pthread_join(st->io_thread, NULL);
#endif
		st->io_thread_started = false;
	}

	if (st->gpu)
		egfx_gpu_2d_destroy(st->gpu);
	for (int r = 0; r < st->grid_cap; r++)
		free(st->grid[r].cells);
	free(st->grid);
	for (int i = 0; i < TERM_MAX_SCROLLBACK; i++)
		free(st->sb_ring[i].cells);
	free(st->shape_buf);
	free(st->ov_shape_buf);
	free(st->label_buf);
	free(st->row_styles);
	egfx_pmutex_destroy(&st->io_mu);
	egfx_pmutex_destroy(&st->mu);
	free(st);
}

static void
term_copy_arg_str (const egfx_val_t *v, char *dst, size_t cap)
{
	if (!dst || cap == 0) return;
	dst[0] = '\0';
	if (!v || v->kind != EGFX_VAL_STRING || !v->as.str.ptr)
		return;
	size_t n = v->as.str.len < cap - 1u ? v->as.str.len : cap - 1u;
	memcpy(dst, v->as.str.ptr, n);
	dst[n] = '\0';
}

static bool
term_call (void *user, const char *method,
           const egfx_val_t *args, size_t nargs,
           egfx_val_t *out_result, char *err_buf, size_t err_cap)
{
	term_state_t *st = (term_state_t *) user;
	if (!st || !method)
		return false;

	if (strcmp(method, "ime-cursor-rect") == 0) {
		float *arr = malloc(5u * sizeof(float));
		if (!arr) return false;
		egfx_pmutex_lock(&st->mu);
		memcpy(arr, st->ime_rect, 4u * sizeof(float));
		arr[4] = st->focused ? 1.0f : 0.0f;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_FLOAT_ARRAY;
		out_result->owned = true;
		out_result->as.f32.ptr = arr;
		out_result->as.f32.len = 5;
		return true;
	}

	if (strcmp(method, "set-focused") == 0) {
		bool foc = (nargs >= 1 && args[0].kind == EGFX_VAL_BOOL && args[0].as.b);
		bool changed = false;
		bool send_foc_ev = false;
		egfx_pmutex_lock(&st->mu);
		if (st->focused != foc) {
			st->focused = foc;
			if (!foc)
				st->preedit[0] = '\0';
			send_foc_ev = st->focus_events;
			st->content_gen++;
			changed = true;
		}
		egfx_pmutex_unlock(&st->mu);
		if (changed && send_foc_ev)
			term_send_pty_bytes(st, (const uint8_t *) (foc ? "\x1b[I" : "\x1b[O"), 3);
		if (changed && st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "set-preedit") == 0) {
		char pre[256] = {0};
		if (nargs >= 1) term_copy_arg_str(&args[0], pre, sizeof pre);
		bool changed = false;
		egfx_pmutex_lock(&st->mu);
		if (strcmp(st->preedit, pre) != 0) {
			snprintf(st->preedit, sizeof st->preedit, "%s", pre);
			st->content_gen++;
			changed = true;
		}
		egfx_pmutex_unlock(&st->mu);
		if (changed && st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "select-all") == 0) {
		char *sel = NULL;
		egfx_pmutex_lock(&st->mu);
		st->has_selection = true;
		st->sel_anchor_row = 0;
		st->sel_anchor_col = 0;
		st->sel_end_row = (st->alt_screen ? 0 : st->sb_count) + st->rows - 1;
		st->sel_end_col = st->cols - 1;
		sel = term_extract_selection_locked(st);
		st->content_gen++;
		egfx_pmutex_unlock(&st->mu);
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		if (sel) {
			out_result->kind = EGFX_VAL_STRING;
			out_result->owned = true;
			out_result->as.str.ptr = sel;
			out_result->as.str.len = strlen(sel);
		} else {
			out_result->kind = EGFX_VAL_NIL;
		}
		return true;
	}

	if (strcmp(method, "connect") == 0) {
		if (nargs < 4) {
			snprintf(err_buf, err_cap, "connect requires (addr token node pty-id)");
			return false;
		}
		egfx_pmutex_lock(&st->io_mu);
		term_copy_arg_str(&args[0], st->sock_addr, sizeof st->sock_addr);
		term_copy_arg_str(&args[1], st->auth_token, sizeof st->auth_token);
		term_copy_arg_str(&args[2], st->node_name, sizeof st->node_name);
		term_copy_arg_str(&args[3], st->pty_id, sizeof st->pty_id);
		atomic_fetch_add_explicit(&st->io_session_epoch, 1, memory_order_acq_rel);
		if (st->sock_fd != TERM_INVALID_SOCK) {
			term_close_sock_raw(st->sock_fd);
			st->sock_fd = TERM_INVALID_SOCK;
		}
		bool start_thread = !st->io_thread_started;
		if (start_thread) {
#ifdef _WIN32
			st->io_thread = CreateThread(NULL, 0, term_io_worker, st, 0, NULL);
			st->io_thread_started = (st->io_thread != NULL);
#else
			st->io_thread_started = (pthread_create(&st->io_thread, NULL, term_io_worker, st) == 0);
#endif
		}
		egfx_pmutex_unlock(&st->io_mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "has-selection") == 0) {
		egfx_pmutex_lock(&st->mu);
		bool hs = st->has_selection;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = hs;
		return true;
	}

	if (strcmp(method, "configure") == 0) {
		/* (font-family font-size bg-hex fg-hex accent-hex dark-p [cursor-style]) */
		char fam[EGFX_FONT_SPEC_CAP] = {0}, bg_s[16] = {0}, fg_s[16] = {0}, ac_s[16] = {0}, cs_s[16] = {0};
		if (nargs >= 1) term_copy_arg_str(&args[0], fam, sizeof fam);
		double fsz = (nargs >= 2 && args[1].kind == EGFX_VAL_DOUBLE) ? args[1].as.d
			: ((nargs >= 2 && args[1].kind == EGFX_VAL_INT) ? (double) args[1].as.i : 0.0);
		if (nargs >= 3) term_copy_arg_str(&args[2], bg_s, sizeof bg_s);
		if (nargs >= 4) term_copy_arg_str(&args[3], fg_s, sizeof fg_s);
		if (nargs >= 5) term_copy_arg_str(&args[4], ac_s, sizeof ac_s);
		bool dark_p = (nargs >= 6) ? (args[5].kind == EGFX_VAL_BOOL ? args[5].as.b : true) : true;
		if (nargs >= 7) term_copy_arg_str(&args[6], cs_s, sizeof cs_s);

		egfx_pmutex_lock(&st->mu);
		if (fam[0])
			snprintf(st->font_family, sizeof st->font_family, "%s", fam);
		if (fsz >= 8.0 && fsz <= 42.0)
			st->font_size = (float) fsz;
		term_parse_hex_color(bg_s, st->bg_rgba);
		term_parse_hex_color(fg_s, st->fg_rgba);
		if (term_parse_hex_color(ac_s, st->accent_rgba)) {
			memcpy(st->cursor_rgba, st->accent_rgba, sizeof st->cursor_rgba);
			memcpy(st->sel_rgba, st->accent_rgba, sizeof st->sel_rgba);
			st->sel_rgba[3] = dark_p ? 0.30f : 0.22f;
		}
		if (cs_s[0]) {
			if (strcmp(cs_s, "bar") == 0)       st->configured_cursor_style = 0;
			else if (strcmp(cs_s, "hbar") == 0) st->configured_cursor_style = 2;
			else                                st->configured_cursor_style = 1;
			if (st->decsusr_override == 0u)
				st->cursor_style = st->configured_cursor_style;
		}
		term_init_palette(st, dark_p);
		st->content_gen++;
		egfx_pmutex_unlock(&st->mu);
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "send-input") == 0 || strcmp(method, "paste") == 0) {
		if (nargs < 1 || args[0].kind != EGFX_VAL_STRING || !args[0].as.str.ptr) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = false;
			return true;
		}
		bool is_paste = (strcmp(method, "paste") == 0);
		bool bp = false;
		egfx_pmutex_lock(&st->mu);
		st->scroll_px = 0.0f;
		st->has_selection = false;
		bp = st->bracketed_paste;
		st->content_gen++;
		egfx_pmutex_unlock(&st->mu);

		const char *s = args[0].as.str.ptr;
		size_t n = args[0].as.str.len;
		if (is_paste && bp && n > 0) {
			char *wrapped = malloc(n + 16u);
			if (wrapped) {
				memcpy(wrapped, "\x1b[200~", 6);
				memcpy(wrapped + 6, s, n);
				memcpy(wrapped + 6 + n, "\x1b[201~", 6);
				term_send_pty_bytes(st, (const uint8_t *) wrapped, n + 12u);
				free(wrapped);
			}
		} else if (n > 0) {
			term_send_pty_bytes(st, (const uint8_t *) s, n);
		}
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "scroll") == 0) {
		double delta = (nargs >= 1 && args[0].kind == EGFX_VAL_DOUBLE) ? args[0].as.d
			: ((nargs >= 1 && args[0].kind == EGFX_VAL_INT) ? (double) args[0].as.i : 0.0);
		bool to_bottom = (nargs >= 2 && args[1].kind == EGFX_VAL_BOOL && args[1].as.b);
		egfx_pmutex_lock(&st->mu);
		if (to_bottom) {
			st->scroll_px = 0.0f;
		} else if (!st->alt_screen) {
			float max_s = (float) st->sb_count * st->cell_h;
			st->scroll_px = fmaxf(0.0f, fminf(max_s, st->scroll_px + (float) delta * st->cell_h));
		}
		st->last_scroll_sec = (st->host && st->host->now_sec) ? st->host->now_sec() : 0.0;
		st->content_gen++;
		egfx_pmutex_unlock(&st->mu);
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "get-selection") == 0) {
		egfx_pmutex_lock(&st->mu);
		char *sel = term_extract_selection_locked(st);
		egfx_pmutex_unlock(&st->mu);
		if (!sel) {
			out_result->kind = EGFX_VAL_NIL;
			return true;
		}
		out_result->kind = EGFX_VAL_STRING;
		out_result->owned = true;
		out_result->as.str.ptr = sel;
		out_result->as.str.len = strlen(sel);
		return true;
	}

	if (strcmp(method, "snapshot-text") == 0) {
		egfx_pmutex_lock(&st->mu);
		int end_r = (st->alt_screen ? 0 : st->sb_count) + st->rows - 1;
		char *txt = term_extract_range_locked(st, 0, 0, end_r, st->cols - 1);
		egfx_pmutex_unlock(&st->mu);
		if (!txt) {
			out_result->kind = EGFX_VAL_NIL;
			return true;
		}
		out_result->kind = EGFX_VAL_STRING;
		out_result->owned = true;
		out_result->as.str.ptr = txt;
		out_result->as.str.len = strlen(txt);
		return true;
	}

	if (strcmp(method, "apply-frame") == 0) {
		const char *raw = NULL;
		size_t rlen = 0;
		if (nargs >= 1 && args[0].kind == EGFX_VAL_STRING && args[0].as.str.ptr) {
			raw = args[0].as.str.ptr;
			rlen = args[0].as.str.len;
		} else if (nargs >= 1 && args[0].kind == EGFX_VAL_BYTES && args[0].as.bytes.ptr) {
			raw = (const char *) args[0].as.bytes.ptr;
			rlen = args[0].as.bytes.len;
		} else {
			snprintf(err_buf, err_cap, "apply-frame requires a binary or base64 frame string");
			return false;
		}
		bool ok = false;
		if (rlen >= 18 && (term_read_u32_le((const uint8_t *) raw) == TERM_MAGIC_B64
		                   || term_read_u32_le((const uint8_t *) raw) == TERM_MAGIC_B64_V2)) {
			ok = term_apply_binary_frame(st, (const uint8_t *) raw, rlen);
		} else {
			size_t blen = 0;
			uint8_t *bin = term_b64_decode(raw, rlen, &blen);
			if (bin) {
				ok = term_apply_binary_frame(st, bin, blen);
				free(bin);
			}
		}
		if (ok && st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = ok;
		return true;
	}

	if (strcmp(method, "set-scale") == 0) {
		double sc = (nargs >= 1 && args[0].kind == EGFX_VAL_DOUBLE) ? args[0].as.d
			: ((nargs >= 1 && args[0].kind == EGFX_VAL_INT) ? (double) args[0].as.i : 0.0);
		egfx_pmutex_lock(&st->mu);
		st->override_scale = sc > 0.25 ? (float) sc : 0.0f;
		st->content_gen++;
		egfx_pmutex_unlock(&st->mu);
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "metrics") == 0) {
		float *arr = malloc(8u * sizeof(float));
		if (!arr) return false;
		egfx_pmutex_lock(&st->mu);
		float sc = (st->override_scale > 0.25f)
			? st->override_scale
			: (st->vp_scale > 0.25f ? st->vp_scale : 2.0f);
		term_refresh_metrics_locked(st, st->vp_phys_w, st->vp_phys_h, sc);
		arr[0] = (float) st->rows;
		arr[1] = (float) st->cols;
		arr[2] = st->cell_w;
		arr[3] = st->cell_h;
		arr[4] = st->cell_baseline_y;
		arr[5] = (float) st->pad_phys_x / sc;
		arr[6] = (float) st->pad_phys_y / sc;
		arr[7] = sc;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_FLOAT_ARRAY;
		out_result->owned = true;
		out_result->as.f32.ptr = arr;
		out_result->as.f32.len = 8;
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown egfx-term method: %s", method);
	return false;
}

const egfx_provider_vtable_t egfx_provider_term_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "egfx-term",
	.create       = term_create,
	.resize       = term_resize,
	.render       = term_render,
	.grab_rgba    = term_grab_rgba,
	.on_input     = term_on_input,
	.destroy      = term_destroy,
	.needs_redraw = term_needs_redraw,
	.call         = term_call,
};
