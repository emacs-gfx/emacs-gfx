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
		} else if (is_bit_char(p[0]) && is_bit_char(p[1])
		           && is_bit_char(p[2]) && p[3] == '\0') {
			/* Compact 3-bit form: egfx:st:<ed><sel><user> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[1] == '1');
			tmp.as.state.user_initiated = (p[2] == '1');
		} else if (is_bit_char(p[0]) && p[1] == ':'
		           && is_bit_char(p[2]) && p[3] == '\0') {
			/* Colon 2-field form: egfx:st:<ed>:<sel> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[2] == '1');
			tmp.as.state.user_initiated = false;
		} else if (is_bit_char(p[0]) && p[1] == ':'
		           && is_bit_char(p[2]) && p[3] == ':'
		           && is_bit_char(p[4]) && p[5] == '\0') {
			/* Colon 3-field form: egfx:st:<ed>:<sel>:<user> */
			tmp.kind = EGFX_WV_MSG_STATE;
			tmp.as.state.editable = (p[0] == '1');
			tmp.as.state.selection = (p[2] == '1');
			tmp.as.state.user_initiated = (p[4] == '1');
		} else {
			tmp.kind = EGFX_WV_MSG_MALFORMED;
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
