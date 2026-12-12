/* egfx_webview_common.c --- Pure-C shared WebView protocol & JS helpers  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#include "egfx_webview_common.h"
#include "egfx_webview_scripts.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Parse a strictly non-negative decimal int with no leading whitespace or sign. */
static bool
parse_nonneg_int (const char **pp, int *out)
{
	const char *p = *pp;
	if (!p || *p < '0' || *p > '9')
		return false;
	uint64_t val = 0;
	while (*p >= '0' && *p <= '9') {
		val = val * 10u + (uint64_t) (*p - '0');
		if (val > (uint64_t) INT_MAX)
			return false;
		p++;
	}
	*pp = p;
	*out = (int) val;
	return true;
}

/* Parse a decimal int with optional leading '-' and no whitespace. */
static bool
parse_signed_int (const char **pp, int *out)
{
	const char *p = *pp;
	if (!p)
		return false;
	bool neg = false;
	if (*p == '-') {
		neg = true;
		p++;
	}
	int mag = 0;
	if (!parse_nonneg_int(&p, &mag))
		return false;
	*pp = p;
	*out = neg ? -mag : mag;
	return true;
}

static int
round_double_to_int (double v)
{
	if (v >= 0.0)
		return (int) (v + 0.5);
	return (int) (v - 0.5);
}

static bool
is_bit_char (char c)
{
	return c == '0' || c == '1';
}

egfx_wv_msg_kind_t
egfx_wv_parse_web_message (const char *msg, egfx_wv_web_msg_t *out)
{
	egfx_wv_web_msg_t tmp;
	memset(&tmp, 0, sizeof tmp);

	if (!msg) {
		tmp.kind = EGFX_WV_MSG_MALFORMED;
		if (out)
			*out = tmp;
		return tmp.kind;
	}

	if (strncmp(msg, "egfx:find:", 10) == 0) {
		const char *p = msg + 10;
		int a = 0, b = 0, c = 0;
		if (!parse_nonneg_int(&p, &a) || *p != ':') {
			tmp.kind = EGFX_WV_MSG_MALFORMED;
		} else {
			p++;
			if (!parse_nonneg_int(&p, &b)) {
				tmp.kind = EGFX_WV_MSG_MALFORMED;
			} else if (*p == '\0') {
				/* 2-field form: egfx:find:<cur>:<total> */
				tmp.kind = EGFX_WV_MSG_FIND;
				tmp.as.find.active_index = a;
				tmp.as.find.total = b;
				tmp.as.find.found = (b > 0);
			} else if (*p == ':') {
				/* 3-field form: egfx:find:<found>:<cur>:<total> */
				p++;
				if (parse_nonneg_int(&p, &c) && *p == '\0'
				    && (a == 0 || a == 1)) {
					tmp.kind = EGFX_WV_MSG_FIND;
					tmp.as.find.found = (a != 0);
					tmp.as.find.active_index = b;
					tmp.as.find.total = c;
				} else {
					tmp.kind = EGFX_WV_MSG_MALFORMED;
				}
			} else {
				tmp.kind = EGFX_WV_MSG_MALFORMED;
			}
		}
		if (out)
			*out = tmp;
		return tmp.kind;
	}

	if (strncmp(msg, "egfx:audio:", 11) == 0) {
		const char *p = msg + 11;
		if (!is_bit_char(p[0])) {
			tmp.kind = EGFX_WV_MSG_MALFORMED;
		} else if (p[1] == '\0') {
			/* 1-field form: egfx:audio:<0|1> */
			tmp.kind = EGFX_WV_MSG_AUDIO;
			tmp.as.audio.playing = (p[0] == '1');
			tmp.as.audio.muted = false;
			tmp.as.audio.has_muted = false;
		} else if (p[1] == ':' && is_bit_char(p[2]) && p[3] == '\0') {
			/* 2-field form: egfx:audio:<playing>:<muted> */
			tmp.kind = EGFX_WV_MSG_AUDIO;
			tmp.as.audio.playing = (p[0] == '1');
			tmp.as.audio.muted = (p[2] == '1');
			tmp.as.audio.has_muted = true;
		} else {
			tmp.kind = EGFX_WV_MSG_MALFORMED;
		}
		if (out)
			*out = tmp;
		return tmp.kind;
	}

	if (strncmp(msg, "egfx:st:", 8) == 0) {
		const char *p = msg + 8;
		if (is_bit_char(p[0]) && is_bit_char(p[1]) && p[2] == '\0') {
			/* Compact 2-bit form: egfx:st:<ed><sel> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[1] == '1');
			tmp.as.state.user_initiated = false;
			tmp.as.state.widget = false;
		} else if (is_bit_char(p[0]) && is_bit_char(p[1])
		           && is_bit_char(p[2]) && p[3] == '\0') {
			/* Compact 3-bit form: egfx:st:<ed><sel><user> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[1] == '1');
			tmp.as.state.user_initiated = (p[2] == '1');
			tmp.as.state.widget = false;
		} else if (is_bit_char(p[0]) && is_bit_char(p[1])
		           && is_bit_char(p[2]) && is_bit_char(p[3]) && p[4] == '\0') {
			/* Compact 4-bit form: egfx:st:<ed><sel><user><widget> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[1] == '1');
			tmp.as.state.user_initiated = (p[2] == '1');
			tmp.as.state.widget = (p[3] == '1');
		} else if (is_bit_char(p[0]) && p[1] == ':'
		           && is_bit_char(p[2]) && p[3] == '\0') {
			/* Colon 2-field form: egfx:st:<ed>:<sel> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[2] == '1');
			tmp.as.state.user_initiated = false;
			tmp.as.state.widget = false;
		} else if (is_bit_char(p[0]) && p[1] == ':'
		           && is_bit_char(p[2]) && p[3] == ':'
		           && is_bit_char(p[4]) && p[5] == '\0') {
			/* Colon 3-field form: egfx:st:<ed>:<sel>:<user> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[2] == '1');
			tmp.as.state.user_initiated = (p[4] == '1');
			tmp.as.state.widget = false;
		} else if (is_bit_char(p[0]) && p[1] == ':'
		           && is_bit_char(p[2]) && p[3] == ':'
		           && is_bit_char(p[4]) && p[5] == ':'
		           && is_bit_char(p[6]) && p[7] == '\0') {
			/* Colon 4-field form: egfx:st:<ed>:<sel>:<user>:<widget> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[2] == '1');
			tmp.as.state.user_initiated = (p[4] == '1');
			tmp.as.state.widget = (p[6] == '1');
		} else {
			tmp.kind = EGFX_WV_MSG_MALFORMED;
		}
		if (out)
			*out = tmp;
		return tmp.kind;
	}

	if (strncmp(msg, "egfx:caret:", 11) == 0) {
		const char *p = msg + 11;
		if (strcmp(p, "none") == 0) {
			tmp.kind = EGFX_WV_MSG_CARET;
			tmp.as.caret.active = false;
		} else {
			int x = 0, y = 0, w = 0, h = 0, vw = 0;
			if (parse_signed_int(&p, &x) && *p == ':'
			    && (p++, parse_signed_int(&p, &y)) && *p == ':'
			    && (p++, parse_nonneg_int(&p, &w)) && *p == ':'
			    && (p++, parse_nonneg_int(&p, &h)) && *p == ':'
			    && (p++, parse_nonneg_int(&p, &vw)) && *p == '\0'
			    && vw > 0
			    && x >= -100000 && x <= 100000
			    && y >= -100000 && y <= 100000
			    && w <= 100000 && h <= 100000 && vw <= 100000) {
				tmp.kind = EGFX_WV_MSG_CARET;
				tmp.as.caret.active = true;
				tmp.as.caret.x = x;
				tmp.as.caret.y = y;
				tmp.as.caret.w = w;
				tmp.as.caret.h = h;
				tmp.as.caret.viewport_w = vw;
			} else {
				tmp.kind = EGFX_WV_MSG_MALFORMED;
			}
		}
		if (out)
			*out = tmp;
		return tmp.kind;
	}

	tmp.kind = EGFX_WV_MSG_CUSTOM;
	if (out)
		*out = tmp;
	return tmp.kind;
}

void
egfx_wv_compute_im_cursor_rect (bool has_dom_caret,
                                int dom_x, int dom_y,
                                int dom_w, int dom_h, int dom_vw,
                                int wk_x, int wk_y,
                                int wk_w, int wk_h,
                                int alloc_x, int alloc_y,
                                int alloc_w, int alloc_h,
                                bool gdk_win_at_origin,
                                egfx_wv_im_rect_t *out)
{
	if (!out)
		return;
	int rx = 0, ry = 0, rw = 1, rh = 1;
	if (has_dom_caret && dom_vw > 0 && alloc_w > 0 && alloc_h > 0) {
		double scale = (double) alloc_w / (double) dom_vw;
		if (scale < 0.1 || scale > 10.0)
			scale = 1.0;
		rx = round_double_to_int((double) dom_x * scale);
		ry = round_double_to_int((double) dom_y * scale);
		rw = round_double_to_int((double) dom_w * scale);
		rh = round_double_to_int((double) dom_h * scale);
	} else {
		rx = gdk_win_at_origin ? wk_x : (wk_x - alloc_x);
		ry = gdk_win_at_origin ? wk_y : (wk_y - alloc_y);
		rw = wk_w;
		rh = wk_h;
	}
	if (rw < 1)
		rw = 1;
	if (rh < 1)
		rh = 1;
	if (alloc_w > 0 && alloc_h > 0) {
		if (rx < 0)
			rx = 0;
		else if (rx >= alloc_w)
			rx = alloc_w - 1;
		if (ry < 0)
			ry = 0;
		else if (ry >= alloc_h)
			ry = alloc_h - 1;
		if (rx + rw > alloc_w)
			rw = alloc_w - rx;
		if (ry + rh > alloc_h)
			rh = alloc_h - ry;
		if (rw < 1)
			rw = 1;
		if (rh < 1)
			rh = 1;
	} else {
		if (rx < 0)
			rx = 0;
		if (ry < 0)
			ry = 0;
	}
	out->x = rx;
	out->y = ry;
	out->w = rw;
	out->h = rh;
}

char *
egfx_wv_build_bootstrap_js (size_t *out_len)
{
	const char *parts[5] = {
		EGFX_WV_BOOTSTRAP_JS_PART1,
		EGFX_WV_BOOTSTRAP_JS_PART2,
		EGFX_WV_BOOTSTRAP_JS_PART3,
		EGFX_WV_BOOTSTRAP_JS_PART4,
		EGFX_WV_BOOTSTRAP_JS_PART5
	};
	size_t lens[5];
	size_t total = 0;
	for (int i = 0; i < 5; i++) {
		lens[i] = strlen(parts[i]);
		total += lens[i];
	}
	char *buf = malloc(total + 1);
	if (!buf) {
		if (out_len)
			*out_len = 0;
		return NULL;
	}
	size_t pos = 0;
	for (int i = 0; i < 5; i++) {
		memcpy(buf + pos, parts[i], lens[i]);
		pos += lens[i];
	}
	buf[pos] = '\0';
	if (out_len)
		*out_len = total;
	return buf;
}

static size_t
js_escaped_len (const char *s)
{
	size_t out = 0;
	for (const unsigned char *p = (const unsigned char *) s; *p; ) {
		unsigned char c = *p;
		if (c == '\\' || c == '"' || c == '\n' || c == '\r' || c == '\t') {
			out += 2;
			p++;
		} else if (c < 0x20) {
			out += 6; /* \u00xx */
			p++;
		} else if (c == 0xE2 && p[1] == 0x80 && (p[2] == 0xA8 || p[2] == 0xA9)) {
			out += 6; /* \u2028 or \u2029 */
			p += 3;
		} else {
			out += 1;
			p++;
		}
	}
	return out;
}

char *
egfx_wv_build_find_js (const char *query, bool backward, bool case_sensitive)
{
	if (!query)
		return NULL;

	static const char prefix[] =
		"(window.__egfxBridge&&window.__egfxBridge.find)?(window.__egfxBridge.find(\"";
	const char *b_str = backward ? "true" : "false";
	const char *c_str = case_sensitive ? "true" : "false";
	size_t esc_len = js_escaped_len(query);
	/* suffix: "\",true,true),true):false" -> max 25 bytes + NUL */
	size_t cap = (sizeof(prefix) - 1) + esc_len + 32;
	char *js = malloc(cap);
	if (!js)
		return NULL;

	size_t pos = sizeof(prefix) - 1;
	memcpy(js, prefix, pos);

	for (const unsigned char *p = (const unsigned char *) query; *p; ) {
		unsigned char c = *p;
		if (c == '\\' || c == '"') {
			js[pos++] = '\\';
			js[pos++] = (char) c;
			p++;
		} else if (c == '\n') {
			js[pos++] = '\\';
			js[pos++] = 'n';
			p++;
		} else if (c == '\r') {
			js[pos++] = '\\';
			js[pos++] = 'r';
			p++;
		} else if (c == '\t') {
			js[pos++] = '\\';
			js[pos++] = 't';
			p++;
		} else if (c < 0x20) {
			pos += (size_t) snprintf(js + pos, cap - pos, "\\u%04x", (unsigned) c);
			p++;
		} else if (c == 0xE2 && p[1] == 0x80 && (p[2] == 0xA8 || p[2] == 0xA9)) {
			pos += (size_t) snprintf(js + pos, cap - pos, "\\u%04x",
			                         p[2] == 0xA8 ? 0x2028u : 0x2029u);
			p += 3;
		} else {
			js[pos++] = (char) c;
			p++;
		}
	}

	snprintf(js + pos, cap - pos, "\",%s,%s),true):false", b_str, c_str);
	return js;
}

const char *
egfx_wv_find_clear_js (void)
{
	return "try{if(window.__egfxBridge)window.__egfxBridge.findClear();"
	       "var s=window.getSelection();if(s)s.removeAllRanges();}catch(e){}";
}

const char *
egfx_wv_set_muted_js (bool muted)
{
	return muted
		? "window.__egfxBridge&&window.__egfxBridge.setMuted(true);"
		: "window.__egfxBridge&&window.__egfxBridge.setMuted(false);";
}

const char *
egfx_wv_escape_active_js (bool dispatch_esc)
{
	return dispatch_esc
		? "(function(){var b=window.__egfxBridge;if(!b)return;"
		  "if(b.escapeActive)b.escapeActive(true);else if(b.blurActive)b.blurActive();})();"
		: "(function(){var b=window.__egfxBridge;if(!b)return;"
		  "if(b.escapeActive)b.escapeActive(false);else if(b.blurActive)b.blurActive();})();";
}

uint64_t
egfx_wv_fnv1a_64 (const char *s)
{
	uint64_t h = 14695981039346656037ULL;
	if (s) {
		for (const unsigned char *p = (const unsigned char *) s; *p; p++) {
			h ^= (uint64_t) *p;
			h *= 1099511628211ULL;
		}
	}
	return h;
}

static char
wv_ascii_lower (char c)
{
	return (c >= 'A' && c <= 'Z') ? (char) (c + ('a' - 'A')) : c;
}

static bool
wv_strncaseeq (const char *a, const char *b, size_t n)
{
	for (size_t i = 0; i < n; i++) {
		if (wv_ascii_lower(a[i]) != wv_ascii_lower(b[i]))
			return false;
	}
	return true;
}

static bool
wv_streq_ci (const char *a, const char *b)
{
	if (!a || !b)
		return false;
	while (*a && *b) {
		if (wv_ascii_lower(*a) != wv_ascii_lower(*b))
			return false;
		a++;
		b++;
	}
	return *a == '\0' && *b == '\0';
}

void
egfx_wv_scheme_policy_init (egfx_wv_scheme_policy_t *p)
{
	if (!p)
		return;
	snprintf(p->default_scheme, sizeof p->default_scheme, "auto");
	p->overrides = NULL;
}

void
egfx_wv_scheme_policy_free (egfx_wv_scheme_policy_t *p)
{
	if (!p)
		return;
	free(p->overrides);
	p->overrides = NULL;
	p->default_scheme[0] = '\0';
}

void
egfx_wv_scheme_policy_set (egfx_wv_scheme_policy_t *p,
                           const char *default_scheme,
                           const char *overrides)
{
	if (!p)
		return;
	if (default_scheme && strcmp(default_scheme, "dark") == 0)
		snprintf(p->default_scheme, sizeof p->default_scheme, "dark");
	else if (default_scheme && strcmp(default_scheme, "light") == 0)
		snprintf(p->default_scheme, sizeof p->default_scheme, "light");
	else
		snprintf(p->default_scheme, sizeof p->default_scheme, "auto");

	free(p->overrides);
	p->overrides = NULL;
	if (overrides && overrides[0]) {
		size_t len = strlen(overrides);
		char *copy = malloc(len + 1);
		if (copy) {
			memcpy(copy, overrides, len + 1);
			p->overrides = copy;
		}
	}
}

bool
egfx_wv_url_scheme_key (const char *url, char *out, size_t out_cap)
{
	if (!url || !out || out_cap < 2)
		return false;
	out[0] = '\0';

	bool is_https = false;
	const char *p = NULL;
	if (wv_strncaseeq(url, "https://", 8)) {
		is_https = true;
		p = url + 8;
	} else if (wv_strncaseeq(url, "http://", 7)) {
		is_https = false;
		p = url + 7;
	} else {
		return false;
	}

	const char *auth_end = p;
	while (*auth_end && *auth_end != '/' && *auth_end != '?' && *auth_end != '#')
		auth_end++;

	/* Strip optional userinfo@ prefix. */
	const char *at = NULL;
	for (const char *q = p; q < auth_end; q++) {
		if (*q == '@')
			at = q;
	}
	if (at)
		p = at + 1;
	if (p >= auth_end)
		return false;

	const char *host = p;
	const char *host_end = auth_end;
	const char *port = NULL;
	const char *port_end = NULL;

	if (*p == '[') {
		const char *rb = memchr(p, ']', (size_t) (auth_end - p));
		if (!rb || rb == p + 1)
			return false;
		host_end = rb + 1;
		if (host_end < auth_end) {
			if (*host_end != ':')
				return false;
			port = host_end + 1;
			port_end = auth_end;
		}
	} else {
		const char *colon = memchr(p, ':', (size_t) (auth_end - p));
		if (colon) {
			host_end = colon;
			port = colon + 1;
			port_end = auth_end;
		}
	}

	size_t hlen = (size_t) (host_end - host);
	if (hlen == 0)
		return false;

	size_t plen = 0;
	if (port && port_end > port) {
		plen = (size_t) (port_end - port);
		for (size_t i = 0; i < plen; i++) {
			if (port[i] < '0' || port[i] > '9')
				return false;
		}
		if ((!is_https && plen == 2 && memcmp(port, "80", 2) == 0)
		    || (is_https && plen == 3 && memcmp(port, "443", 3) == 0))
			plen = 0;
	}

	size_t need = hlen + (plen > 0 ? 1 + plen : 0);
	if (need + 1 > out_cap)
		return false;

	for (size_t i = 0; i < hlen; i++)
		out[i] = wv_ascii_lower(host[i]);
	if (plen > 0) {
		out[hlen] = ':';
		memcpy(out + hlen + 1, port, plen);
	}
	out[need] = '\0';
	return true;
}

const char *
egfx_wv_scheme_policy_resolve (const egfx_wv_scheme_policy_t *p, const char *url)
{
	const char *fallback = (p && p->default_scheme[0]) ? p->default_scheme : "auto";
	if (!p || !p->overrides || !p->overrides[0] || !url || !url[0])
		return fallback;

	char key[256];
	if (!egfx_wv_url_scheme_key(url, key, sizeof key))
		return fallback;
	size_t klen = strlen(key);

	const char *cur = p->overrides;
	while (*cur) {
		while (*cur == ',' || *cur == ';' || *cur == '\n' || *cur == '\r'
		       || *cur == ' ' || *cur == '\t')
			cur++;
		if (!*cur)
			break;
		const char *end = cur;
		while (*end && *end != ',' && *end != ';' && *end != '\n' && *end != '\r')
			end++;
		const char *eq = memchr(cur, '=', (size_t) (end - cur));
		if (eq && eq > cur && eq + 1 < end) {
			const char *ke = eq;
			while (ke > cur && (ke[-1] == ' ' || ke[-1] == '\t'))
				ke--;
			const char *vs = eq + 1;
			while (vs < end && (*vs == ' ' || *vs == '\t'))
				vs++;
			const char *ve = end;
			while (ve > vs && (ve[-1] == ' ' || ve[-1] == '\t'))
				ve--;
			size_t eklen = (size_t) (ke - cur);
			size_t evlen = (size_t) (ve - vs);
			if (eklen == klen && wv_strncaseeq(cur, key, klen)) {
				if (evlen == 4 && wv_strncaseeq(vs, "dark", 4))
					return "dark";
				if (evlen == 5 && wv_strncaseeq(vs, "light", 5))
					return "light";
			}
		}
		cur = end;
	}
	return fallback;
}

static bool
wv_strcasestr_p (const char *hay, const char *needle)
{
	if (!hay || !needle || !needle[0])
		return false;
	size_t nlen = strlen(needle);
	for (const char *p = hay; *p; p++) {
		if (wv_strncaseeq(p, needle, nlen))
			return true;
	}
	return false;
}

bool
egfx_wv_is_auth_popup_url (const char *url)
{
	if (!url || !url[0])
		return false;
	/* Only classify http(s) endpoints. */
	if (!wv_strncaseeq(url, "https://", 8) && !wv_strncaseeq(url, "http://", 7))
		return false;
	static const char *const markers[] = {
		"accounts.google.",
		"appleid.apple.com/auth",
		"login.microsoftonline.com/",
		"login.live.com/oauth",
		"github.com/login/oauth",
		"auth0.com/authorize",
		"oauth2/authorize",
		"oauth/authorize",
		"/gsi/select",
		"/gsi/transform",
		"/o/oauth2/",
		"reddit.com/api/v1/authorize",
		"reddit.com/svc/shreddit/account",
		"facebook.com/v",
		"api.twitter.com/oauth",
		"x.com/i/oauth",
		"discord.com/oauth2/authorize",
		NULL
	};
	for (int i = 0; markers[i]; i++) {
		if (wv_strcasestr_p(url, markers[i]))
			return true;
	}
	return false;
}

bool
egfx_wv_should_open_popup (const char *url,
                           bool has_size,
                           bool has_pos,
                           bool show_toolbar,
                           bool is_link_click)
{
	/* Empty / about:blank script windows always require a live WindowProxy so
	   the opener can write or navigate them (`var w = window.open("", ...)`). */
	if (!url || !url[0] || wv_strncaseeq(url, "about:blank", 11))
		return true;
	/* Explicit popup features (`width=`, `height=`, `left=`, `top=`, `popup`,
	   or `toolbar=no`) indicate a script-driven dialog/OAuth popup. */
	if (has_size || has_pos || !show_toolbar)
		return true;
	/* Script-initiated OAuth/SSO windows (e.g., Google Sign-In on Reddit) need
	   `window.opener` even when the caller omitted explicit size features. */
	if (!is_link_click && egfx_wv_is_auth_popup_url(url))
		return true;
	return false;
}

bool
egfx_wv_extract_host (const char *url_or_host, char *out, size_t out_cap)
{
	if (!url_or_host || !out || out_cap < 2)
		return false;
	const char *p = url_or_host;
	while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
		p++;
	if (!*p)
		return false;

	const char *scheme_sep = strstr(p, "://");
	if (scheme_sep) {
		p = scheme_sep + 3;
	} else {
		/* Reject non-HTTP(S) schemes like about:blank / data: / file: */
		const char *colon = strchr(p, ':');
		const char *slash = strchr(p, '/');
		if (colon && (!slash || colon < slash)) {
			const char *q = colon + 1;
			bool all_digits = (*q >= '0' && *q <= '9');
			while (all_digits && *q && *q != '/' && *q != '?' && *q != '#') {
				if (*q < '0' || *q > '9')
					all_digits = false;
				q++;
			}
			if (!all_digits)
				return false;
		}
	}

	const char *auth_end = p;
	while (*auth_end && *auth_end != '/' && *auth_end != '?' && *auth_end != '#'
	       && *auth_end != ' ' && *auth_end != '\t' && *auth_end != '\r' && *auth_end != '\n')
		auth_end++;
	if (auth_end == p)
		return false;

	const char *at = NULL;
	for (const char *q = p; q < auth_end; q++) {
		if (*q == '@')
			at = q;
	}
	if (at)
		p = at + 1;

	const char *host = p;
	const char *host_end = auth_end;
	if (p < auth_end && *p == '[') {
		const char *rb = memchr(p, ']', (size_t) (auth_end - p));
		if (!rb || rb <= p + 1)
			return false;
		host = p + 1;
		host_end = rb;
	} else {
		const char *colon = memchr(p, ':', (size_t) (auth_end - p));
		if (colon)
			host_end = colon;
	}

	while (host < host_end && *host == '.')
		host++;
	while (host_end > host && host_end[-1] == '.')
		host_end--;

	size_t hlen = (size_t) (host_end - host);
	if (hlen == 0 || hlen + 1 > out_cap)
		return false;
	for (size_t i = 0; i < hlen; i++)
		out[i] = wv_ascii_lower(host[i]);
	out[hlen] = '\0';
	return true;
}

bool
egfx_wv_domain_matches (const char *candidate, const char *target_domain)
{
	char cand[256];
	char targ[256];
	if (!egfx_wv_extract_host(candidate, cand, sizeof cand))
		return false;
	if (!egfx_wv_extract_host(target_domain, targ, sizeof targ))
		return false;
	size_t clen = strlen(cand);
	size_t tlen = strlen(targ);
	if (clen == tlen)
		return strcmp(cand, targ) == 0;
	if (clen > tlen && cand[clen - tlen - 1] == '.')
		return strcmp(cand + (clen - tlen), targ) == 0;
	return false;
}

void
egfx_wv_sb_init (egfx_wv_strbuf_t *sb)
{
	if (!sb)
		return;
	sb->buf = NULL;
	sb->len = 0;
	sb->cap = 0;
	sb->oom = false;
}

void
egfx_wv_sb_free (egfx_wv_strbuf_t *sb)
{
	if (!sb)
		return;
	free(sb->buf);
	sb->buf = NULL;
	sb->len = 0;
	sb->cap = 0;
	sb->oom = false;
}

static bool
wv_sb_reserve (egfx_wv_strbuf_t *sb, size_t extra)
{
	if (!sb || sb->oom)
		return false;
	size_t need = sb->len + extra + 1;
	if (need <= sb->cap)
		return true;
	size_t ncap = sb->cap ? sb->cap * 2 : 256;
	while (ncap < need) {
		if (ncap > ((size_t) 1 << 28)) {
			sb->oom = true;
			return false;
		}
		ncap *= 2;
	}
	char *nb = realloc(sb->buf, ncap);
	if (!nb) {
		sb->oom = true;
		return false;
	}
	sb->buf = nb;
	sb->cap = ncap;
	return true;
}

bool
egfx_wv_sb_append_n (egfx_wv_strbuf_t *sb, const char *s, size_t n)
{
	if (!sb || sb->oom)
		return false;
	if (!wv_sb_reserve(sb, n))
		return false;
	if (n > 0 && s)
		memcpy(sb->buf + sb->len, s, n);
	sb->len += n;
	sb->buf[sb->len] = '\0';
	return true;
}

bool
egfx_wv_sb_append (egfx_wv_strbuf_t *sb, const char *s)
{
	if (!s)
		return true;
	return egfx_wv_sb_append_n(sb, s, strlen(s));
}

bool
egfx_wv_sb_append_json_str (egfx_wv_strbuf_t *sb, const char *s)
{
	if (!egfx_wv_sb_append_n(sb, "\"", 1))
		return false;
	if (s) {
		for (const unsigned char *p = (const unsigned char *) s; *p; p++) {
			unsigned char c = *p;
			if (c == '"' || c == '\\') {
				char esc[2] = { '\\', (char) c };
				if (!egfx_wv_sb_append_n(sb, esc, 2))
					return false;
			} else if (c == '\n') {
				if (!egfx_wv_sb_append_n(sb, "\\n", 2))
					return false;
			} else if (c == '\r') {
				if (!egfx_wv_sb_append_n(sb, "\\r", 2))
					return false;
			} else if (c == '\t') {
				if (!egfx_wv_sb_append_n(sb, "\\t", 2))
					return false;
			} else if (c < 0x20) {
				char u[7];
				snprintf(u, sizeof u, "\\u%04x", (unsigned) c);
				if (!egfx_wv_sb_append_n(sb, u, 6))
					return false;
			} else {
				char ch = (char) c;
				if (!egfx_wv_sb_append_n(sb, &ch, 1))
					return false;
			}
		}
	}
	return egfx_wv_sb_append_n(sb, "\"", 1);
}

bool
egfx_wv_sb_append_cookie_json (egfx_wv_strbuf_t *sb,
                               bool *first,
                               const char *name,
                               const char *domain,
                               const char *path,
                               bool secure,
                               bool http_only,
                               bool session,
                               double expires,
                               size_t value_len)
{
	if (!sb || !first)
		return false;
	if (!*first) {
		if (!egfx_wv_sb_append_n(sb, ",", 1))
			return false;
	}
	*first = false;
	if (!egfx_wv_sb_append(sb, "{\"name\":")
	    || !egfx_wv_sb_append_json_str(sb, name ? name : "")
	    || !egfx_wv_sb_append(sb, ",\"domain\":")
	    || !egfx_wv_sb_append_json_str(sb, domain ? domain : "")
	    || !egfx_wv_sb_append(sb, ",\"path\":")
	    || !egfx_wv_sb_append_json_str(sb, (path && path[0]) ? path : "/"))
		return false;
	char tail[160];
	long long exp_i = (expires > 0.0) ? (long long) expires : 0;
	int n = snprintf(tail, sizeof tail,
	                 ",\"secure\":%s,\"httpOnly\":%s,\"session\":%s,\"expires\":%lld,\"valueLen\":%zu}",
	                 secure ? "true" : "false",
	                 http_only ? "true" : "false",
	                 session ? "true" : "false",
	                 exp_i,
	                 value_len);
	if (n < 0 || (size_t) n >= sizeof tail)
		return false;
	return egfx_wv_sb_append_n(sb, tail, (size_t) n);
}

bool
egfx_wv_sb_append_cookie_export_json (egfx_wv_strbuf_t *sb,
                                      bool *first,
                                      const char *name,
                                      const char *value,
                                      const char *domain,
                                      const char *path,
                                      bool secure,
                                      bool http_only,
                                      bool session,
                                      double expires,
                                      const char *same_site)
{
	if (!sb || !first)
		return false;
	if (!*first) {
		if (!egfx_wv_sb_append_n(sb, ",", 1))
			return false;
	}
	*first = false;
	const char *val_s = value ? value : "";
	size_t value_len = strlen(val_s);
	const char *ss_norm = "";
	if (same_site && same_site[0]) {
		if (wv_streq_ci(same_site, "Strict"))
			ss_norm = "Strict";
		else if (wv_streq_ci(same_site, "Lax"))
			ss_norm = "Lax";
		else if (wv_streq_ci(same_site, "None"))
			ss_norm = "None";
	}
	if (!egfx_wv_sb_append(sb, "{\"name\":")
	    || !egfx_wv_sb_append_json_str(sb, name ? name : "")
	    || !egfx_wv_sb_append(sb, ",\"value\":")
	    || !egfx_wv_sb_append_json_str(sb, val_s)
	    || !egfx_wv_sb_append(sb, ",\"domain\":")
	    || !egfx_wv_sb_append_json_str(sb, domain ? domain : "")
	    || !egfx_wv_sb_append(sb, ",\"path\":")
	    || !egfx_wv_sb_append_json_str(sb, (path && path[0]) ? path : "/"))
		return false;
	char tail[192];
	long long exp_i = (expires > 0.0) ? (long long) expires : 0;
	int n = snprintf(tail, sizeof tail,
	                 ",\"secure\":%s,\"httpOnly\":%s,\"session\":%s,\"expires\":%lld,\"sameSite\":\"%s\",\"valueLen\":%zu}",
	                 secure ? "true" : "false",
	                 http_only ? "true" : "false",
	                 session ? "true" : "false",
	                 exp_i,
	                 ss_norm,
	                 value_len);
	if (n < 0 || (size_t) n >= sizeof tail)
		return false;
	return egfx_wv_sb_append_n(sb, tail, (size_t) n);
}
