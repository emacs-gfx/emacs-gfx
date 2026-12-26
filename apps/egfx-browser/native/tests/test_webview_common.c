/* test_webview_common.c --- Standalone C11 unit tests for shared WebView glue  -*- c-file-style: "linux" -*-

   Zero external dependencies (pure ISO C11).  Verifies:
     - `egfx_wv_parse_web_message' across find, audio, state, malformed,
       boundary, and custom pass-through payloads
     - `egfx_wv_build_bootstrap_js' assembly of all 5 script parts
     - `egfx_wv_build_find_js' JS string escaping (quotes, backslashes,
       newlines, control bytes, U+2028/U+2029, UTF-8 CJK/emoji) and flags
     - `egfx_wv_find_clear_js' and `egfx_wv_set_muted_js' snippets
     - `egfx_wv_fnv1a_64' determinism and official FNV-1a 64-bit vectors

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#include "egfx_webview_common.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_passed = 0;
static int g_failed = 0;

#define CHECK(cond) do { \
	if (cond) { \
		g_passed++; \
	} else { \
		g_failed++; \
		fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
	} \
} while (0)

static void
test_parse_find (void)
{
	egfx_wv_web_msg_t m;

	/* 3-field bridge format: egfx:find:<found>:<cur>:<total> */
	CHECK(egfx_wv_parse_web_message("egfx:find:0:0:0", &m) == EGFX_WV_MSG_FIND);
	CHECK(m.kind == EGFX_WV_MSG_FIND);
	CHECK(m.as.find.found == false);
	CHECK(m.as.find.active_index == 0);
	CHECK(m.as.find.total == 0);

	CHECK(egfx_wv_parse_web_message("egfx:find:1:3:12", &m) == EGFX_WV_MSG_FIND);
	CHECK(m.as.find.found == true);
	CHECK(m.as.find.active_index == 3);
	CHECK(m.as.find.total == 12);

	/* 2-field format: egfx:find:<cur>:<total> */
	CHECK(egfx_wv_parse_web_message("egfx:find:2:7", &m) == EGFX_WV_MSG_FIND);
	CHECK(m.as.find.found == true);
	CHECK(m.as.find.active_index == 2);
	CHECK(m.as.find.total == 7);

	CHECK(egfx_wv_parse_web_message("egfx:find:0:0", &m) == EGFX_WV_MSG_FIND);
	CHECK(m.as.find.found == false);
	CHECK(m.as.find.active_index == 0);
	CHECK(m.as.find.total == 0);

	/* INT_MAX boundary */
	char max_msg[64];
	snprintf(max_msg, sizeof max_msg, "egfx:find:1:%d:%d", INT_MAX, INT_MAX);
	CHECK(egfx_wv_parse_web_message(max_msg, &m) == EGFX_WV_MSG_FIND);
	CHECK(m.as.find.found == true);
	CHECK(m.as.find.active_index == INT_MAX);
	CHECK(m.as.find.total == INT_MAX);

	/* Overflow and malformed payloads */
	CHECK(egfx_wv_parse_web_message("egfx:find:1:2147483648:1", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:1:1:99999999999999999", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:1", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:abc:1:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:2:1:3", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:-1:2:3", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:1:-2:3", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:1:2:3:4", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find:1:2:3x", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:find: 1:2:3", &m) == EGFX_WV_MSG_MALFORMED);
}

static void
test_parse_audio (void)
{
	egfx_wv_web_msg_t m;

	/* 2-field bridge format: egfx:audio:<playing>:<muted> */
	CHECK(egfx_wv_parse_web_message("egfx:audio:0:0", &m) == EGFX_WV_MSG_AUDIO);
	CHECK(m.as.audio.playing == false);
	CHECK(m.as.audio.muted == false);
	CHECK(m.as.audio.has_muted == true);

	CHECK(egfx_wv_parse_web_message("egfx:audio:1:0", &m) == EGFX_WV_MSG_AUDIO);
	CHECK(m.as.audio.playing == true);
	CHECK(m.as.audio.muted == false);
	CHECK(m.as.audio.has_muted == true);

	CHECK(egfx_wv_parse_web_message("egfx:audio:1:1", &m) == EGFX_WV_MSG_AUDIO);
	CHECK(m.as.audio.playing == true);
	CHECK(m.as.audio.muted == true);
	CHECK(m.as.audio.has_muted == true);

	/* 1-field format: egfx:audio:<0|1> */
	CHECK(egfx_wv_parse_web_message("egfx:audio:1", &m) == EGFX_WV_MSG_AUDIO);
	CHECK(m.as.audio.playing == true);
	CHECK(m.as.audio.muted == false);
	CHECK(m.as.audio.has_muted == false);

	CHECK(egfx_wv_parse_web_message("egfx:audio:0", &m) == EGFX_WV_MSG_AUDIO);
	CHECK(m.as.audio.playing == false);
	CHECK(m.as.audio.has_muted == false);

	/* Malformed audio messages */
	CHECK(egfx_wv_parse_web_message("egfx:audio:", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:audio:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:audio:1:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:audio:1:0:1", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:audio:true", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:audio:1x", &m) == EGFX_WV_MSG_MALFORMED);
}

static void
test_parse_state (void)
{
	egfx_wv_web_msg_t m;

	/* Compact 2-bit, 3-bit, and 4-bit forms emitted by bootstrap JS */
	CHECK(egfx_wv_parse_web_message("egfx:st:10", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == true);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == false);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:011", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == false);
	CHECK(m.as.state.selection == true);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:111", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == true);
	CHECK(m.as.state.selection == true);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:0011", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == false);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == true);

	CHECK(egfx_wv_parse_web_message("egfx:st:1010", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == true);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:1011", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == true);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == true);

	/* Colon-separated forms */
	CHECK(egfx_wv_parse_web_message("egfx:st:1:0", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == true);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == false);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:0:1:1", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == false);
	CHECK(m.as.state.selection == true);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == false);

	CHECK(egfx_wv_parse_web_message("egfx:st:0:0:1:1", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == false);
	CHECK(m.as.state.selection == false);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == true);

	CHECK(egfx_wv_parse_web_message("egfx:st:0:1:1:1", &m) == EGFX_WV_MSG_STATE);
	CHECK(m.as.state.editable == false);
	CHECK(m.as.state.selection == true);
	CHECK(m.as.state.user_initiated == true);
	CHECK(m.as.state.widget == true);

	/* Malformed state messages */
	CHECK(egfx_wv_parse_web_message("egfx:st:", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:1", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:20", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:10101", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:1:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:1:0:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:0:0:1:2", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:st:10x", &m) == EGFX_WV_MSG_MALFORMED);
}

static void
test_parse_custom_and_null (void)
{
	egfx_wv_web_msg_t m;

	CHECK(egfx_wv_parse_web_message(NULL, &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message(NULL, NULL) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("hello world", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:hover:https://example.com", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:click:101", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:open-bg:https://a.test", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:console:warn:msg", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:hints:cancel", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:fullscreen:1", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:fullscreen:0", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:zoom:1.2500", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:nav-btn:back", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:nav-btn:forward", &m) == EGFX_WV_MSG_CUSTOM);
	CHECK(egfx_wv_parse_web_message("egfx:find:1:2:5", NULL) == EGFX_WV_MSG_FIND);
}

static void
test_bootstrap_js (void)
{
	size_t len = 0;
	char *js = egfx_wv_build_bootstrap_js(&len);
	CHECK(js != NULL);
	if (!js)
		return;
	CHECK(len > 1000);
	CHECK(len == strlen(js));
	CHECK(strncmp(js, "(function(){", 12) == 0);
	CHECK(len >= 5 && strcmp(js + len - 5, "})();") == 0);
	/* Verify content from all 5 script parts is assembled in order */
	const char *p1 = strstr(js, "egfx:open-bg:");
	const char *p2 = strstr(js, "egfx:find:");
	const char *p3 = strstr(js, "egfx:console:");
	const char *p4 = strstr(js, "function applyFont(");
	const char *p5 = strstr(js, "function smartScroll(");
	CHECK(p1 != NULL && p2 != NULL && p3 != NULL && p4 != NULL && p5 != NULL);
	CHECK(p1 < p2 && p2 < p3 && p3 < p4 && p4 < p5);
	CHECK(strstr(js, "Object.defineProperty(window,'__egfxBridge'") != NULL);
	/* Anti-flash dark-mode state machine invariants (Issue #2) */
	CHECK(strstr(js, "function probeWithoutShield(") != NULL);
	CHECK(strstr(js, "function isDarkExemptDoc(") != NULL);
	CHECK(strstr(js, "data-egfx-start") != NULL);
	CHECK(strstr(js, "data-egfx-builtin") != NULL);
	CHECK(strstr(js, "egfx:first-paint") != NULL);
	CHECK(strstr(js, "function pageIsDarkNow(") != NULL);
	CHECK(strstr(js, "function countCorsLinks(") != NULL);
	CHECK(strstr(js, "function waitForDarkReady(") != NULL);
	CHECK(strstr(js, "data-color-mode") != NULL);
	CHECK(strstr(js, "background-image:none!important;") != NULL);
	/* Fast Dark Reader suspend/resume, Shadow DOM & atomic transition freeze */
	CHECK(strstr(js, "function drSuspend(") != NULL);
	CHECK(strstr(js, "function drResume(") != NULL);
	CHECK(strstr(js, "function freezeTransitions(") != NULL);
	CHECK(strstr(js, "function isDrAdoptedSheet(") != NULL);
	CHECK(strstr(js, "egfx:need-darkreader") != NULL);
	CHECK(strstr(js, "darkReaderSuspended") != NULL);
	/* Selection preservation focus-loss gating + Shadow DOM composed ranges (Issue #14 / PR #3) */
	CHECK(strstr(js, "winFocused") != NULL);
	CHECK(strstr(js, "function restoreSel(fromBlur)") != NULL);
	CHECK(strstr(js, "function clearSelection(") != NULL);
	CHECK(strstr(js, "function syncSelection(") != NULL);
	CHECK(strstr(js, "function deepSelRange(") != NULL);
	CHECK(strstr(js, "function snapSel(") != NULL);
	CHECK(strstr(js, "function ensureSelCssIn(") != NULL);
	CHECK(strstr(js, "getComposedRanges") != NULL);
	CHECK(strstr(js, "setBaseAndExtent") != NULL);
	CHECK(strstr(js, "selectedRange:selectedRange") != NULL);
	CHECK(strstr(js, "clearSelection:clearSelection") != NULL);
	CHECK(strstr(js, "syncSelection:syncSelection") != NULL);
	/* Interactive ARIA widget & modal focus tracking + Escape dismissal (Issue #22, #31) */
	CHECK(strstr(js, "function isWidgetEl(") != NULL);
	CHECK(strstr(js, "function isPopupBox(") != NULL);
	CHECK(strstr(js, "function controlledPopupOf(") != NULL);
	CHECK(strstr(js, "function activePopupWidget(") != NULL);
	CHECK(strstr(js, "aria-controls") != NULL);
	CHECK(strstr(js, "function watchWidget(") != NULL);
	CHECK(strstr(js, "function watchRoot(") != NULL);
	CHECK(strstr(js, "function escapeActive(") != NULL);
	CHECK(strstr(js, "menuitemradio") != NULL);
	CHECK(strstr(js, "aria-haspopup") != NULL);
	CHECK(strstr(js, "escapeActive:escapeActive") != NULL);
	CHECK(strstr(js, "markUserAct:markUser") != NULL);
	CHECK(strstr(js, "focusVisible:true") != NULL);
	/* Media player & fullscreen widget focus retention */
	CHECK(strstr(js, "function isFullscreenActive(") != NULL);
	CHECK(strstr(js, "function mediaPlayerOf(") != NULL);
	CHECK(strstr(js, "function activeMediaWidget(") != NULL);
	CHECK(strstr(js, "fullscreenchange") != NULL);
	/* Scroll-gated hover preview & fast scroll-target metrics */
	CHECK(strstr(js, "function flushHoverIpc(") != NULL);
	CHECK(strstr(js, "lastScrollAt") != NULL);
	CHECK(strstr(js, "lastScrollEl") != NULL);
	/* macOS WebKit MSE missing-'ended' watchdog */
	CHECK(strstr(js, "window.__egfxMacWebKit") != NULL);
	CHECK(strstr(js, "function mediaEndStuck(") != NULL);
	CHECK(strstr(js, "function recoverEndedMedia(") != NULL);
	CHECK(strstr(js, "function watchMediaDoc(") != NULL);
	/* Escape JS snippet generator */
	CHECK(strstr(egfx_wv_escape_active_js(true), "escapeActive(true)") != NULL);
	CHECK(strstr(egfx_wv_escape_active_js(false), "escapeActive(false)") != NULL);
	/* Lean state machine: no polling loops or CDN regex band-aids */
	CHECK(strstr(js, "setInterval(") == NULL || strstr(js, "dkWaitPoll") == NULL);
	CHECK(strstr(js, "dkCssPoll") == NULL);
	CHECK(strstr(js, "NON_LAYOUT_CSS_RE") == NULL);
	free(js);
}

static void
test_find_and_mute_js (void)
{
	CHECK(egfx_wv_build_find_js(NULL, false, false) == NULL);

	char *simple = egfx_wv_build_find_js("Emacs", false, true);
	CHECK(simple != NULL);
	if (simple) {
		CHECK(strcmp(simple,
		             "(window.__egfxBridge&&window.__egfxBridge.find)?"
		             "(window.__egfxBridge.find(\"Emacs\",false,true),true):false") == 0);
		free(simple);
	}

	/* Quotes, backslashes, newlines, tabs, control byte, U+2028/U+2029, UTF-8 */
	const char *tricky = "a\"b\\c\nd\re\tf\x01\x1f\xe2\x80\xa8\xe2\x80\xa9你好🚀";
	char *esc = egfx_wv_build_find_js(tricky, true, false);
	CHECK(esc != NULL);
	if (esc) {
		const char *expected =
			"(window.__egfxBridge&&window.__egfxBridge.find)?"
			"(window.__egfxBridge.find(\"a\\\"b\\\\c\\nd\\re\\tf\\u0001\\u001f"
			"\\u2028\\u2029你好🚀\",true,false),true):false";
		CHECK(strcmp(esc, expected) == 0);
		free(esc);
	}

	const char *clr = egfx_wv_find_clear_js();
	CHECK(clr != NULL);
	CHECK(strstr(clr, "__egfxBridge.findClear()") != NULL);
	CHECK(strstr(clr, "removeAllRanges()") != NULL);

	const char *m_on = egfx_wv_set_muted_js(true);
	const char *m_off = egfx_wv_set_muted_js(false);
	CHECK(m_on != NULL && strstr(m_on, "setMuted(true)") != NULL);
	CHECK(m_off != NULL && strstr(m_off, "setMuted(false)") != NULL);
}

static void
test_fnv1a_64 (void)
{
	/* Standard FNV-1a 64-bit reference test vectors */
	CHECK(egfx_wv_fnv1a_64(NULL) == 14695981039346656037ULL);
	CHECK(egfx_wv_fnv1a_64("") == 0xcbf29ce484222325ULL);
	CHECK(egfx_wv_fnv1a_64("a") == 0xaf63dc4c8601ec8cULL);
	CHECK(egfx_wv_fnv1a_64("foobar") == 0x85944171f73967e8ULL);

	/* Determinism and collision separation */
	const char *rules1 = "[{\"trigger\":{\"url-filter\":\".*ads.*\"},\"action\":{\"type\":\"block\"}}]";
	const char *rules2 = "[{\"trigger\":{\"url-filter\":\".*trk.*\"},\"action\":{\"type\":\"block\"}}]";
	CHECK(egfx_wv_fnv1a_64(rules1) == egfx_wv_fnv1a_64(rules1));
	CHECK(egfx_wv_fnv1a_64(rules1) != egfx_wv_fnv1a_64(rules2));
}

static void
test_scheme_policy (void)
{
	char key[512];
	CHECK(egfx_wv_url_scheme_key("https://Emacs-China.ORG/t/1", key, sizeof key));
	CHECK(strcmp(key, "emacs-china.org") == 0);
	CHECK(egfx_wv_url_scheme_key("http://emacs-china.org:80/foo", key, sizeof key));
	CHECK(strcmp(key, "emacs-china.org") == 0);
	CHECK(egfx_wv_url_scheme_key("https://emacs-china.org:443/", key, sizeof key));
	CHECK(strcmp(key, "emacs-china.org") == 0);
	CHECK(egfx_wv_url_scheme_key("http://localhost:3000/app", key, sizeof key));
	CHECK(strcmp(key, "localhost:3000") == 0);
	CHECK(egfx_wv_url_scheme_key("https://user:pw@[::1]:8443/x", key, sizeof key));
	CHECK(strcmp(key, "[::1]:8443") == 0);
	CHECK(egfx_wv_url_scheme_key("file:///tmp/a.html?raw=1#sec-2", key, sizeof key));
	CHECK(strcmp(key, "file:///tmp/a.html") == 0);
	CHECK(egfx_wv_url_scheme_key("FILE://localhost/tmp/a,b=1;2.html#top", key, sizeof key));
	CHECK(strcmp(key, "file:///tmp/a%2Cb%3D1%3B2.html") == 0);
	CHECK(egfx_wv_url_scheme_key("file:///c:/Docs/manual.html#intro", key, sizeof key));
	CHECK(strcmp(key, "file:///C:/Docs/manual.html") == 0);
	CHECK(!egfx_wv_url_scheme_key("file://", key, sizeof key));
	CHECK(!egfx_wv_url_scheme_key("file://?only", key, sizeof key));
	CHECK(!egfx_wv_url_scheme_key("about:blank", key, sizeof key));
	CHECK(!egfx_wv_url_scheme_key(NULL, key, sizeof key));

	egfx_wv_scheme_policy_t pol;
	egfx_wv_scheme_policy_init(&pol);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "https://example.com/"), "auto") == 0);

	egfx_wv_scheme_policy_set(
		&pol, "dark",
		"emacs-china.org=light,localhost:3000=light,"
		"file:///tmp/a.html=light,file:///tmp/a%2Cb%3D1%3B2.html=light");
	/* Both HTTP and HTTPS match host key seamlessly (redirect-safe). */
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "https://emacs-china.org/"), "light") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "http://emacs-china.org/"), "light") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "http://localhost:3000/"), "light") == 0);
	/* Per-file overrides match across #fragment, ?query, and escaped delimiters. */
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "file:///tmp/a.html"), "light") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "file:///tmp/a.html#chapter-3"), "light") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "file://localhost/tmp/a,b=1;2.html?v=1"), "light") == 0);
	/* Different file, port, or host falls back to default_scheme. */
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "file:///tmp/other.html"), "dark") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "http://localhost:8080/"), "dark") == 0);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "https://www.baidu.com/"), "dark") == 0);

	/* Clearing overrides reverts to default. */
	egfx_wv_scheme_policy_set(&pol, "light", "");
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "https://emacs-china.org/"), "light") == 0);
	egfx_wv_scheme_policy_set(&pol, "dark", NULL);
	CHECK(strcmp(egfx_wv_scheme_policy_resolve(&pol, "https://emacs-china.org/"), "dark") == 0);
	egfx_wv_scheme_policy_free(&pol);
}

static void
test_popup_classification (void)
{
	/* Normal <a target="_blank"> links open in a new Emacs tab. */
	CHECK(!egfx_wv_should_open_popup("https://example.com/page", false, false, true, true));
	CHECK(!egfx_wv_should_open_popup("https://github.com/emacs-gfx/egfx-browser", false, false, true, false));
	CHECK(!egfx_wv_should_open_popup("https://accounts.google.com/o/oauth2/v2/auth", false, false, true, true));

	/* Empty / about:blank script popups must keep window.opener. */
	CHECK(egfx_wv_should_open_popup(NULL, false, false, true, false));
	CHECK(egfx_wv_should_open_popup("", false, false, true, false));
	CHECK(egfx_wv_should_open_popup("about:blank", false, false, true, false));

	/* Sized / positioned / toolbar-less popups (standard window.open OAuth). */
	CHECK(egfx_wv_should_open_popup("https://example.com/auth", true, false, true, false));
	CHECK(egfx_wv_should_open_popup("https://example.com/auth", false, true, true, false));
	CHECK(egfx_wv_should_open_popup("https://example.com/auth", false, false, false, false));

	/* Script-opened OAuth/SSO URLs even without explicit size features. */
	CHECK(egfx_wv_is_auth_popup_url("https://accounts.google.com/gsi/select?client_id=abc"));
	CHECK(egfx_wv_is_auth_popup_url("https://accounts.google.com/o/oauth2/v2/auth?scope=email"));
	CHECK(egfx_wv_is_auth_popup_url("https://github.com/login/oauth/authorize?client_id=1"));
	CHECK(!egfx_wv_is_auth_popup_url("https://www.reddit.com/r/emacs/"));
	CHECK(egfx_wv_should_open_popup("https://accounts.google.com/gsi/select?client_id=abc",
	                                false, false, true, false));
}

static void
test_domain_matching_and_cookie_json (void)
{
	char host[256];
	CHECK(egfx_wv_extract_host("https://WWW.BiliBili.com:8443/video/1", host, sizeof host));
	CHECK(strcmp(host, "www.bilibili.com") == 0);
	CHECK(egfx_wv_extract_host(".github.com", host, sizeof host));
	CHECK(strcmp(host, "github.com") == 0);
	CHECK(egfx_wv_extract_host("http://127.0.0.1:8080/login", host, sizeof host));
	CHECK(strcmp(host, "127.0.0.1") == 0);
	CHECK(egfx_wv_extract_host("http://[::1]:3000/a", host, sizeof host));
	CHECK(strcmp(host, "::1") == 0);
	CHECK(!egfx_wv_extract_host("about:blank", host, sizeof host));
	CHECK(!egfx_wv_extract_host("file:///tmp/a.html", host, sizeof host));

	/* Strict domain boundary matching */
	CHECK(egfx_wv_domain_matches("bilibili.com", "bilibili.com"));
	CHECK(egfx_wv_domain_matches(".bilibili.com", "bilibili.com"));
	CHECK(egfx_wv_domain_matches("passport.bilibili.com", "bilibili.com"));
	CHECK(egfx_wv_domain_matches("https://www.bilibili.com/x", "bilibili.com"));
	CHECK(!egfx_wv_domain_matches("evil-bilibili.com", "bilibili.com"));
	CHECK(!egfx_wv_domain_matches("bilibili.com.evil.org", "bilibili.com"));
	CHECK(!egfx_wv_domain_matches("other.example", "bilibili.com"));
	CHECK(egfx_wv_domain_matches("127.0.0.1", "127.0.0.1"));

	/* JSON cookie list builder with escaping */
	egfx_wv_strbuf_t sb;
	egfx_wv_sb_init(&sb);
	bool first = true;
	CHECK(egfx_wv_sb_append(&sb, "["));
	CHECK(egfx_wv_sb_append_cookie_json(&sb, &first, "SESS\"DATA", ".bilibili.com", "/",
	                                    true, true, false, 1800000000.0, 42));
	CHECK(egfx_wv_sb_append_cookie_json(&sb, &first, "vis", "www.bilibili.com", "/v",
	                                    false, false, true, 0.0, 5));
	CHECK(egfx_wv_sb_append(&sb, "]"));
	CHECK(!sb.oom && sb.buf != NULL);
	if (sb.buf) {
		const char *want =
			"[{\"name\":\"SESS\\\"DATA\",\"domain\":\".bilibili.com\",\"path\":\"/\","
			"\"secure\":true,\"httpOnly\":true,\"session\":false,\"expires\":1800000000,\"valueLen\":42},"
			"{\"name\":\"vis\",\"domain\":\"www.bilibili.com\",\"path\":\"/v\","
			"\"secure\":false,\"httpOnly\":false,\"session\":true,\"expires\":0,\"valueLen\":5}]";
		CHECK(strcmp(sb.buf, want) == 0);
	}
	egfx_wv_sb_free(&sb);
	/* Full cookie export JSON (includes value & sameSite) & record parser */
	egfx_wv_sb_init(&sb);
	first = true;
	CHECK(egfx_wv_sb_append(&sb, "["));
	CHECK(egfx_wv_sb_append_cookie_export_json(&sb, &first, "sid", "tok\"123",
	                                           ".example.com", "/", true, true,
	                                           false, 1900000000.0, "Lax"));
	CHECK(egfx_wv_sb_append_cookie_export_json(&sb, &first, "xsite", "v2",
	                                           ".example.com", "/", true, false,
	                                           true, 0.0, "none"));
	CHECK(egfx_wv_sb_append(&sb, "]"));
	CHECK(!sb.oom && sb.buf != NULL);
	if (sb.buf) {
		CHECK(strstr(sb.buf, "\"value\":\"tok\\\"123\"") != NULL);
		CHECK(strstr(sb.buf, "\"sameSite\":\"Lax\"") != NULL);
		CHECK(strstr(sb.buf, "\"sameSite\":\"None\"") != NULL);
		CHECK(strstr(sb.buf, "\"valueLen\":7") != NULL);
	}
	egfx_wv_sb_free(&sb);

	char raw_ck[] =
		"sid\x1f" "sec_val\x1f" ".example.com\x1f" "/\x1f" "1900000000\x1f" "1\x1f" "1\x1f" "Lax\x1e"
		"theme\x1f" "dark\x1f" "example.com\x1f" "/app\x1f" "0\x1f" "0\x1f" "0\x1f";
	egfx_wv_cookie_t *parsed_ck = NULL;
	size_t nck = egfx_wv_parse_cookie_records(raw_ck, &parsed_ck);
	CHECK(nck == 2 && parsed_ck != NULL);
	if (nck == 2 && parsed_ck) {
		CHECK(strcmp(parsed_ck[0].name, "sid") == 0);
		CHECK(strcmp(parsed_ck[0].value, "sec_val") == 0);
		CHECK(strcmp(parsed_ck[0].domain, ".example.com") == 0);
		CHECK(parsed_ck[0].secure && parsed_ck[0].http_only);
		CHECK(strcmp(parsed_ck[0].same_site, "Lax") == 0);
		CHECK(strcmp(parsed_ck[1].name, "theme") == 0);
		CHECK(strcmp(parsed_ck[1].value, "dark") == 0);
		CHECK(!parsed_ck[1].secure && !parsed_ck[1].http_only);
	}
	free(parsed_ck);
}

static void
test_parse_caret_and_im_rect (void)
{
	egfx_wv_web_msg_t m;

	CHECK(egfx_wv_parse_web_message("egfx:caret:none", &m) == EGFX_WV_MSG_CARET);
	CHECK(!m.as.caret.active);

	CHECK(egfx_wv_parse_web_message("egfx:caret:120:45:2:20:800", &m) == EGFX_WV_MSG_CARET);
	CHECK(m.as.caret.active);
	CHECK(m.as.caret.x == 120 && m.as.caret.y == 45);
	CHECK(m.as.caret.w == 2 && m.as.caret.h == 20 && m.as.caret.viewport_w == 800);

	/* Signed negative x/y when caret slightly scrolled off-edge */
	CHECK(egfx_wv_parse_web_message("egfx:caret:-10:-4:1:18:640", &m) == EGFX_WV_MSG_CARET);
	CHECK(m.as.caret.active && m.as.caret.x == -10 && m.as.caret.y == -4);

	/* Malformed caret messages */
	CHECK(egfx_wv_parse_web_message("egfx:caret:", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:caret:1:2:3:4", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:caret:1:2:3:4:0", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:caret:1:2:-3:4:800", &m) == EGFX_WV_MSG_MALFORMED);
	CHECK(egfx_wv_parse_web_message("egfx:caret:1:2:3:4:800:extra", &m) == EGFX_WV_MSG_MALFORMED);

	/* DOM caret with DPI 1.25x (alloc_w=1000, innerWidth=800 -> scale=1.25) */
	egfx_wv_im_rect_t r;
	egfx_wv_compute_im_cursor_rect(true, 100, 100, 2, 20, 800,
	                               0, 756, 1, 20,
	                               0, 0, 1000, 700, true, &r);
	CHECK(r.x == 125 && r.y == 125 && r.w == 3 && r.h == 25);

	/* DOM caret with zoom 1.5x + DPI 1.25x (alloc_w=1000, innerWidth=533 -> scale=1.876) */
	egfx_wv_compute_im_cursor_rect(true, 100, 100, 2, 20, 533,
	                               0, 1135, 1, 30,
	                               0, 0, 1000, 700, true, &r);
	CHECK(r.x == 188 && r.y == 188 && r.w == 4 && r.h == 38);

	/* DOM caret scrolled out of bounds gets safely clamped inside viewport */
	egfx_wv_compute_im_cursor_rect(true, -20, 900, 2, 24, 800,
	                               0, 0, 1, 20,
	                               0, 0, 800, 600, true, &r);
	CHECK(r.x == 0 && r.y == 599 && r.w == 2 && r.h == 1);

	/* Fallback without DOM caret on new GtkEventBox host (gdk_win_at_origin=true) */
	egfx_wv_compute_im_cursor_rect(false, 0, 0, 0, 0, 0,
	                               120, 80, 2, 22,
	                               0, 0, 800, 600, true, &r);
	CHECK(r.x == 120 && r.y == 80 && r.w == 2 && r.h == 22);

	/* Fallback without DOM caret on legacy NO_WINDOW host (compensates double alloc offset) */
	egfx_wv_compute_im_cursor_rect(false, 0, 0, 0, 0, 0,
	                               320, 120, 2, 22,
	                               200, 40, 800, 600, false, &r);
	CHECK(r.x == 120 && r.y == 80 && r.w == 2 && r.h == 22);
}

static void
test_scroll_and_checkpoint_bridge (void)
{
	int sx = -1, sy = -1;
	double ratio = -1.0;
	CHECK(egfx_wv_parse_scroll_message("egfx:scroll:0:1240:0.4250", &sx, &sy, &ratio));
	CHECK(sx == 0 && sy == 1240);
	CHECK(ratio > 0.4249 && ratio < 0.4251);

	CHECK(egfx_wv_parse_scroll_message("egfx:scroll:48:900", &sx, &sy, &ratio));
	CHECK(sx == 48 && sy == 900 && ratio == 0.0);

	CHECK(egfx_wv_parse_scroll_message("egfx:scroll:10:20:1.5", NULL, NULL, &ratio));
	CHECK(ratio == 1.0);

	CHECK(!egfx_wv_parse_scroll_message(NULL, &sx, &sy, &ratio));
	CHECK(!egfx_wv_parse_scroll_message("egfx:scroll:", &sx, &sy, &ratio));
	CHECK(!egfx_wv_parse_scroll_message("egfx:scroll:10", &sx, &sy, &ratio));
	CHECK(!egfx_wv_parse_scroll_message("egfx:scroll:-1:20", &sx, &sy, &ratio));
	CHECK(!egfx_wv_parse_scroll_message("egfx:scroll:10:20:abc", &sx, &sy, &ratio));
	CHECK(!egfx_wv_parse_scroll_message("egfx:hover:https://x", &sx, &sy, &ratio));

	size_t len = 0;
	char *js = egfx_wv_build_bootstrap_js(&len);
	CHECK(js != NULL && len > 1000);
	if (js) {
		CHECK(strstr(js, "egfx:scroll:") != NULL);
		CHECK(strstr(js, "captureCheckpoint") != NULL);
		CHECK(strstr(js, "restoreCheckpoint") != NULL);
	}
	free(js);
}

static void
test_inline_nav_url_normalization (void)
{
	CHECK(egfx_wv_is_data_html_uri("data:text/html;charset=utf-8;base64,PCFkb2N0eXBl"));
	CHECK(egfx_wv_is_data_html_uri("DATA:TEXT/HTML;base64,AAAA"));
	CHECK(egfx_wv_is_data_html_uri("data:text/html,<h1>Hi</h1>"));
	CHECK(!egfx_wv_is_data_html_uri("data:image/png;base64,AAAA"));
	CHECK(!egfx_wv_is_data_html_uri("data:text/htmlx,foo"));
	CHECK(!egfx_wv_is_data_html_uri("https://example.com/"));
	CHECK(!egfx_wv_is_data_html_uri("about:blank"));
	CHECK(!egfx_wv_is_data_html_uri(""));
	CHECK(!egfx_wv_is_data_html_uri(NULL));

	bool inline_nav = true;
	const char *synth = "data:text/html;charset=utf-8;base64,PCFkb2N0eXBlIGh0bWw+";
	const char *res = egfx_wv_normalize_inline_nav_url(&inline_nav, synth);
	CHECK(res != NULL && strcmp(res, "about:blank") == 0);
	CHECK(inline_nav == true);

	/* about:blank keeps inline_nav active across NavigateToString completion */
	const char *blank = "about:blank";
	CHECK(egfx_wv_normalize_inline_nav_url(&inline_nav, blank) == blank);
	CHECK(inline_nav == true);

	/* Empty or NULL URLs leave inline_nav unchanged */
	CHECK(egfx_wv_normalize_inline_nav_url(&inline_nav, "")[0] == '\0');
	CHECK(egfx_wv_normalize_inline_nav_url(&inline_nav, NULL) == NULL);
	CHECK(inline_nav == true);

	/* Real navigation clears inline_nav and returns original URL */
	const char *real_url = "https://github.com/emacs-gfx/egfx-browser";
	CHECK(egfx_wv_normalize_inline_nav_url(&inline_nav, real_url) == real_url);
	CHECK(inline_nav == false);

	/* Once cleared, explicit user data:text/html navigations pass through unchanged */
	const char *user_data = "data:text/html,<h1>User</h1>";
	CHECK(egfx_wv_normalize_inline_nav_url(&inline_nav, user_data) == user_data);
	CHECK(inline_nav == false);
}

static void
test_init_args_parser (void)
{
	char prof[128], dl[128], ua[128], proxy[128], scheme[32], def_scheme[32], bg[32];
	char *overrides = NULL;
	egfx_wv_config_t cfg;

	/* Empty / NULL init_args */
	CHECK(egfx_wv_parse_init_args(NULL, &cfg, prof, sizeof prof, dl, sizeof dl,
	                              ua, sizeof ua, proxy, sizeof proxy,
	                              scheme, sizeof scheme, def_scheme, sizeof def_scheme,
	                              bg, sizeof bg, &overrides));
	CHECK(cfg.profile_dir == NULL && cfg.ephemeral == false && overrides == NULL);

	/* Legacy bare profile_dir */
	CHECK(egfx_wv_parse_init_args("/tmp/my-profile", &cfg, prof, sizeof prof, dl, sizeof dl,
	                              ua, sizeof ua, proxy, sizeof proxy,
	                              scheme, sizeof scheme, def_scheme, sizeof def_scheme,
	                              bg, sizeof bg, &overrides));
	CHECK(cfg.profile_dir != NULL && strcmp(cfg.profile_dir, "/tmp/my-profile") == 0);
	CHECK(cfg.ephemeral == false && cfg.emacs_file_chooser == false);

	/* Structured newline-delimited key=value format */
	const char *full =
		"profile=/var/browser/work\n"
		"download_dir=/var/downloads\n"
		"file_chooser=emacs\n"
		"ephemeral=true\n"
		"user_agent=Mozilla/5.0 Custom\n"
		"proxy=socks5h://127.0.0.1:1080\n"
		"color_scheme=dark\n"
		"color_scheme_default=auto\n"
		"color_scheme_overrides=github.com=dark,news.ycombinator.com=light\n"
		"bg_color=#1e2030";
	CHECK(egfx_wv_parse_init_args(full, &cfg, prof, sizeof prof, dl, sizeof dl,
	                              ua, sizeof ua, proxy, sizeof proxy,
	                              scheme, sizeof scheme, def_scheme, sizeof def_scheme,
	                              bg, sizeof bg, &overrides));
	CHECK(cfg.profile_dir && strcmp(cfg.profile_dir, "/var/browser/work") == 0);
	CHECK(cfg.download_dir && strcmp(cfg.download_dir, "/var/downloads") == 0);
	CHECK(cfg.emacs_file_chooser == true);
	CHECK(cfg.ephemeral == true);
	CHECK(cfg.user_agent && strcmp(cfg.user_agent, "Mozilla/5.0 Custom") == 0);
	CHECK(cfg.proxy && strcmp(cfg.proxy, "socks5h://127.0.0.1:1080") == 0);
	CHECK(cfg.color_scheme && strcmp(cfg.color_scheme, "dark") == 0);
	CHECK(cfg.color_scheme_default && strcmp(cfg.color_scheme_default, "auto") == 0);
	CHECK(cfg.bg_color && strcmp(cfg.bg_color, "#1e2030") == 0);
	CHECK(cfg.color_scheme_overrides != NULL
	      && strcmp(cfg.color_scheme_overrides,
	                "github.com=dark,news.ycombinator.com=light") == 0);
	free(overrides);
}

static void
test_zoom_and_bg_colors (void)
{
	volatile double zero = 0.0;
	double nan_val = zero / zero;
	CHECK(egfx_wv_clamp_zoom(nan_val) == 1.0);
	CHECK(egfx_wv_clamp_zoom(0.05) == 0.25);
	CHECK(egfx_wv_clamp_zoom(-2.0) == 0.25);
	CHECK(egfx_wv_clamp_zoom(1.35) > 1.349 && egfx_wv_clamp_zoom(1.35) < 1.351);
	CHECK(egfx_wv_clamp_zoom(9.0) == 5.0);

	uint8_t u8[3] = { 0, 0, 0 };
	double f64[3] = { 0.0, 0.0, 0.0 };
	char norm[8] = "";
	CHECK(egfx_wv_parse_hex_rgb("  #1E2030 \t", u8, f64, norm));
	CHECK(u8[0] == 0x1E && u8[1] == 0x20 && u8[2] == 0x30);
	CHECK(strcmp(norm, "#1e2030") == 0);
	CHECK(f64[0] > 0.117 && f64[0] < 0.118);

	CHECK(egfx_wv_parse_hex_rgb("abcdef", u8, NULL, norm));
	CHECK(u8[0] == 0xAB && u8[1] == 0xCD && u8[2] == 0xEF);
	CHECK(strcmp(norm, "#abcdef") == 0);

	CHECK(!egfx_wv_parse_hex_rgb(NULL, u8, f64, norm));
	CHECK(!egfx_wv_parse_hex_rgb("", u8, f64, norm));
	CHECK(!egfx_wv_parse_hex_rgb("#12345", u8, f64, norm));
	CHECK(!egfx_wv_parse_hex_rgb("#1234567", u8, f64, norm));
	CHECK(!egfx_wv_parse_hex_rgb("#12345g", u8, f64, norm));

	const uint8_t custom[3] = { 16, 32, 48 };
	CHECK(egfx_wv_resolve_bg_rgb(true, custom, "light", false, u8, f64, norm));
	CHECK(u8[0] == 16 && u8[1] == 32 && u8[2] == 48 && strcmp(norm, "#102030") == 0);

	CHECK(egfx_wv_resolve_bg_rgb(false, custom, "dark", false, u8, f64, norm));
	CHECK(u8[0] == 24 && u8[1] == 26 && u8[2] == 27 && strcmp(norm, "#181a1b") == 0);

	CHECK(egfx_wv_resolve_bg_rgb(false, custom, "light", false, u8, f64, norm));
	CHECK(u8[0] == 255 && u8[1] == 255 && u8[2] == 255 && strcmp(norm, "#ffffff") == 0);

	/* Auto scheme: native backdrop when fallback_light=false, white on Win32 fallback_light=true */
	CHECK(!egfx_wv_resolve_bg_rgb(false, custom, "auto", false, u8, f64, norm));
	CHECK(egfx_wv_resolve_bg_rgb(false, custom, "auto", true, u8, f64, norm));
	CHECK(u8[0] == 255 && strcmp(norm, "#ffffff") == 0);
}

static void
test_clear_types_and_proxy_parser (void)
{
	const uint32_t all_m = (EGFX_WV_CLEAR_ALL | EGFX_WV_CLEAR_COOKIES
	                        | EGFX_WV_CLEAR_CACHE | EGFX_WV_CLEAR_STORAGE);
	CHECK(egfx_wv_parse_clear_types(NULL) == all_m);
	CHECK(egfx_wv_parse_clear_types("") == all_m);
	CHECK(egfx_wv_parse_clear_types("   ") == all_m);
	CHECK(egfx_wv_parse_clear_types("cookies, all") == all_m);
	CHECK(egfx_wv_parse_clear_types("cookies,cache")
	      == (EGFX_WV_CLEAR_COOKIES | EGFX_WV_CLEAR_CACHE));
	CHECK(egfx_wv_parse_clear_types("STORAGE") == EGFX_WV_CLEAR_STORAGE);
	CHECK(egfx_wv_parse_clear_types("bogus") == 0u);

	egfx_wv_proxy_spec_t ps;
	CHECK(!egfx_wv_parse_proxy(NULL, &ps));
	CHECK(!egfx_wv_parse_proxy("   ", &ps));
	CHECK(!egfx_wv_parse_proxy("ftp://127.0.0.1:21", &ps));
	CHECK(!egfx_wv_parse_proxy("http://127.0.0.1:7890 --evil-flag", &ps));
	CHECK(!egfx_wv_parse_proxy("http://127.0.0.1:99999", &ps));

	CHECK(egfx_wv_parse_proxy(" direct ", &ps));
	CHECK(ps.mode == EGFX_WV_PROXY_DIRECT);
	CHECK(strcmp(ps.chromium_args, "--no-proxy-server") == 0);

	CHECK(egfx_wv_parse_proxy("http://127.0.0.1:7890/", &ps));
	CHECK(ps.mode == EGFX_WV_PROXY_HTTP && ps.port == 7890);
	CHECK(strcmp(ps.host, "127.0.0.1") == 0 && strcmp(ps.port_str, "7890") == 0);
	CHECK(strcmp(ps.normalized_uri, "http://127.0.0.1:7890") == 0);
	CHECK(strcmp(ps.chromium_args, "--proxy-server=http://127.0.0.1:7890") == 0);

	CHECK(egfx_wv_parse_proxy("https://proxy.example.com", &ps));
	CHECK(ps.mode == EGFX_WV_PROXY_HTTPS && ps.port == 443);

	CHECK(egfx_wv_parse_proxy("127.0.0.1:7891", &ps));
	CHECK(ps.mode == EGFX_WV_PROXY_HTTP && ps.port == 7891);
	CHECK(strcmp(ps.normalized_uri, "http://127.0.0.1:7891") == 0);
	CHECK(strcmp(ps.chromium_args, "--proxy-server=127.0.0.1:7891") == 0);

	CHECK(egfx_wv_parse_proxy("socks5h://user%40corp:p%3Aass@[::1]:1081/", &ps));
	CHECK(ps.mode == EGFX_WV_PROXY_SOCKS5 && ps.remote_dns == true);
	CHECK(strcmp(ps.host, "::1") == 0 && ps.port == 1081);
	CHECK(strcmp(ps.username, "user@corp") == 0);
	CHECK(strcmp(ps.password, "p:ass") == 0);
	CHECK(strcmp(ps.normalized_uri, "socks5://user%40corp:p%3Aass@[::1]:1081") == 0);
	CHECK(strcmp(ps.chromium_args,
	             "--proxy-server=socks5://user%40corp:p%3Aass@[::1]:1081 "
	             "--proxy-bypass-list=<-loopback>") == 0);
}

static void
test_fullpage_metrics_and_js_b64_decoders (void)
{
	CHECK(strstr(egfx_wv_fullpage_probe_js(), "scrollWidth") != NULL);

	double w = 0.0, h = 0.0, sx = 0.0, sy = 0.0;
	bool scrolled = false;
	CHECK(egfx_wv_parse_fullpage_metrics("{\"w\":1200,\"h\":3450.2,\"sx\":0,\"sy\":420.5}",
	                                     1.5, 800.0, 600.0, 8192.0, 16384.0,
	                                     &w, &h, &sx, &sy, &scrolled));
	CHECK(w == 1800.0 && h == 5176.0);
	CHECK(sx == 0.0 && sy > 420.4 && sy < 420.6 && scrolled == true);

	/* Clamping to max bounds + un-scrolled threshold */
	CHECK(egfx_wv_parse_fullpage_metrics("{\"w\":9000,\"h\":20000,\"sx\":0.1,\"sy\":0.2}",
	                                     1.0, 800.0, 600.0, 8192.0, 16384.0,
	                                     &w, &h, &sx, &sy, &scrolled));
	CHECK(w == 8192.0 && h == 16384.0 && scrolled == false);

	/* Fallback dimensions when JSON is absent */
	CHECK(!egfx_wv_parse_fullpage_metrics(NULL, 1.0, 1024.0, 768.0, 8192.0, 16384.0,
	                                      &w, &h, &sx, &sy, &scrolled));
	CHECK(w == 1024.0 && h == 768.0 && scrolled == false);

	double cw = 0.0, ch = 0.0;
	const char *cdp_layout =
		"{\"contentSize\":{\"x\":0,\"y\":0,\"width\":1440,\"height\":24000},"
		"\"cssContentSize\":{\"x\":0,\"y\":0,\"width\":1280,\"height\":4200}}";
	CHECK(egfx_wv_parse_cdp_box(cdp_layout, "\"cssContentSize\"", 16384.0, &cw, &ch));
	CHECK(cw == 1280.0 && ch == 4200.0);
	CHECK(egfx_wv_parse_cdp_box(cdp_layout, "\"contentSize\"", 16384.0, &cw, &ch));
	CHECK(cw == 1440.0 && ch == 16384.0);

	char rjs[192];
	egfx_wv_format_scroll_restore_js(12.5, 640.0, rjs, sizeof rjs);
	CHECK(strstr(rjs, "window.scrollTo") != NULL && strstr(rjs, "640.00") != NULL);

	/* JSON-encoded eval-js decoding (ASCII, escapes, surrogate pair, lone surrogate) */
	char *d_null = egfx_wv_decode_json_js_result("null");
	char *d_undef = egfx_wv_decode_json_js_result("undefined");
	CHECK(d_null && d_null[0] == '\0');
	CHECK(d_undef && d_undef[0] == '\0');
	free(d_null);
	free(d_undef);

	CHECK(egfx_wv_decode_json_js_result("42") == NULL);
	CHECK(egfx_wv_decode_json_js_result("{\"ok\":true}") == NULL);

	char *d_str = egfx_wv_decode_json_js_result("\"line1\\n\\u4E2D\\uD83D\\uDE00\"");
	CHECK(d_str != NULL && strcmp(d_str, "line1\n\xE4\xB8\xAD\xF0\x9F\x98\x80") == 0);
	free(d_str);

	char *d_lone = egfx_wv_decode_json_js_result("\"bad\\uD800tail\"");
	CHECK(d_lone != NULL && strcmp(d_lone, "bad\xEF\xBF\xBDtail") == 0);
	free(d_lone);

	/* Base64 PNG magic header decode (`\x89PNG\r\n\x1a\n' -> `iVBORw0KGgo=') */
	size_t blen = 0;
	uint8_t *bbytes = egfx_wv_decode_base64(" iVBORw0K\nGgo= ", 14, &blen);
	CHECK(bbytes != NULL && blen == 8);
	if (bbytes && blen == 8) {
		CHECK(bbytes[0] == 0x89 && bbytes[1] == 'P' && bbytes[2] == 'N' && bbytes[3] == 'G');
		CHECK(bbytes[4] == 0x0D && bbytes[5] == 0x0A && bbytes[6] == 0x1A && bbytes[7] == 0x0A);
	}
	free(bbytes);
}

static void
test_win32_path_and_download_interrupt_reasons (void)
{
	char p1[128] = "c:/Users/xxx/Downloads\\test.txt";
	egfx_wv_normalize_win32_path(p1);
	CHECK(strcmp(p1, "c:\\Users\\xxx\\Downloads\\test.txt") == 0);

	char p2[128] = "C://Users///foo//Downloads/";
	egfx_wv_normalize_win32_path(p2);
	CHECK(strcmp(p2, "C:\\Users\\foo\\Downloads\\") == 0);

	char p3[128] = "//fileserver/share//sub/dir/report.pdf";
	egfx_wv_normalize_win32_path(p3);
	CHECK(strcmp(p3, "\\\\fileserver\\share\\sub\\dir\\report.pdf") == 0);

	char p4[128] = "\\\\?\\C:/Users/\xE5\xBC\xA0\xE4\xB8\x89/Downloads\\file.txt";
	egfx_wv_normalize_win32_path(p4);
	CHECK(strcmp(p4, "\\\\?\\C:\\Users\\\xE5\xBC\xA0\xE4\xB8\x89\\Downloads\\file.txt") == 0);

	char p5[16] = "C:/";
	egfx_wv_normalize_win32_path(p5);
	CHECK(strcmp(p5, "C:\\") == 0);

	char p6[8] = "";
	egfx_wv_normalize_win32_path(p6);
	CHECK(p6[0] == '\0');
	egfx_wv_normalize_win32_path(NULL);

	/* WebView2 COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON labels and cancel bits. */
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(0), "None") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(1), "File failed") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(2), "File access denied") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(3), "Disk full") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(26), "User canceled") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(27), "User shutdown") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(28), "User paused") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(29), "Download process crashed") == 0);
	CHECK(strcmp(egfx_wv_win32_download_interrupt_reason_name(999), "Download interrupted") == 0);
	CHECK(egfx_wv_win32_download_reason_is_cancel(26));
	CHECK(egfx_wv_win32_download_reason_is_cancel(27));
	CHECK(!egfx_wv_win32_download_reason_is_cancel(1));
	CHECK(!egfx_wv_win32_download_reason_is_cancel(28));
	CHECK(!egfx_wv_win32_download_reason_is_cancel(29));
	CHECK(!egfx_wv_win32_download_reason_is_cancel(30));
}

int
main (void)
{
	test_parse_find();
	test_parse_audio();
	test_parse_state();
	test_parse_custom_and_null();
	test_parse_caret_and_im_rect();
	test_bootstrap_js();
	test_find_and_mute_js();
	test_fnv1a_64();
	test_scheme_policy();
	test_popup_classification();
	test_domain_matching_and_cookie_json();
	test_scroll_and_checkpoint_bridge();
	test_inline_nav_url_normalization();
	test_init_args_parser();
	test_zoom_and_bg_colors();
	test_clear_types_and_proxy_parser();
	test_fullpage_metrics_and_js_b64_decoders();
	test_win32_path_and_download_interrupt_reasons();

	printf("test_webview_common: %d passed, %d failed\n", g_passed, g_failed);
	return g_failed == 0 ? 0 : 1;
}
