/* egfx_webview_common.h --- Pure-C shared WebView protocol & JS helpers  -*- c-file-style: "linux" -*-

   Zero-dependency ISO C11 utilities shared across macOS WKWebView, Linux
   WebKitGTK, and Windows Edge WebView2 backends so web-message parsing,
   bootstrap script assembly, find/mute JS snippets, and rule hashing
   never diverge across operating systems.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#ifndef EGFX_WEBVIEW_COMMON_H
#define EGFX_WEBVIEW_COMMON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Structured classification of incoming JS -> native `egfx' web messages. */
typedef enum {
	EGFX_WV_MSG_CUSTOM = 0,
	EGFX_WV_MSG_FIND,
	EGFX_WV_MSG_AUDIO,
	EGFX_WV_MSG_STATE,
	EGFX_WV_MSG_CARET,
	EGFX_WV_MSG_MALFORMED
} egfx_wv_msg_kind_t;

typedef struct {
	egfx_wv_msg_kind_t kind;
	union {
		struct {
			bool found;
			int  active_index;
			int  total;
		} find;
		struct {
			bool playing;
			bool muted;
			bool has_muted;
		} audio;
		struct {
			bool editable;
			bool selection;
			bool user_initiated;
			bool widget;
		} state;
		struct {
			bool active;
			int  x;
			int  y;
			int  w;
			int  h;
			int  viewport_w;
		} caret;
	} as;
} egfx_wv_web_msg_t;

/* Parse an incoming web-message string from the page JS bridge:
     - `egfx:find:<found>:<idx>:<total>' or `egfx:find:<idx>:<total>'
     - `egfx:audio:<playing>:<muted>' or `egfx:audio:<playing>'
     - `egfx:st:<ed><sel>[<user>[<widget>]]' or colon-separated form
     - `egfx:caret:none' or `egfx:caret:<x>:<y>:<w>:<h>:<viewport_w>'
     - Any other non-NULL string -> EGFX_WV_MSG_CUSTOM (pass-through)
     - NULL or malformed internal message -> EGFX_WV_MSG_MALFORMED
   OUT may be NULL if only the classification kind is needed. */
egfx_wv_msg_kind_t egfx_wv_parse_web_message (const char *msg,
                                              egfx_wv_web_msg_t *out);

/* Resolved GTK/IME cursor rectangle in WebView client-window coordinates. */
typedef struct {
	int x;
	int y;
	int w;
	int h;
} egfx_wv_im_rect_t;

/* Compute client-window-local IME cursor rectangle for Linux WebKitGTK.
   When HAS_DOM_CARET is true and DOM_VW / ALLOC_W / ALLOC_H are positive,
   converts DOM CSS viewport pixels (DOM_X, DOM_Y, DOM_W, DOM_H) using the
   live scale factor ALLOC_W / DOM_VW (covering page zoom + DPI scaling) and
   clamps inside the WebView viewport.  Otherwise falls back to WebKitGTK's
   (WK_X, WK_Y, WK_W, WK_H), removing double allocation offset when the host
   container does not isolate WebKitWebView's GdkWindow at (0, 0). */
void egfx_wv_compute_im_cursor_rect (bool has_dom_caret,
                                     int dom_x, int dom_y,
                                     int dom_w, int dom_h, int dom_vw,
                                     int wk_x, int wk_y,
                                     int wk_w, int wk_h,
                                     int alloc_x, int alloc_y,
                                     int alloc_w, int alloc_h,
                                     bool gdk_win_at_origin,
                                     egfx_wv_im_rect_t *out);

/* Assemble the complete 5-part document-start bootstrap JS into a newly
   allocated NUL-terminated buffer (caller frees).  Writes byte length into
   *OUT_LEN when non-NULL.  Returns NULL on allocation failure. */
char       *egfx_wv_build_bootstrap_js (size_t *out_len);

/* Build a JS expression invoking `window.__egfxBridge.find(query, back, cs)'
   with safe JS string literal escaping (quotes, backslashes, controls, and
   UTF-8 U+2028/U+2029 separators; other UTF-8 preserved verbatim).
   Returns a malloc'd string (caller frees), or NULL when QUERY is NULL or
   allocation fails.  Evaluates to boolean true when the bridge handled find,
   or false if `__egfxBridge' is absent (allowing native fallback). */
char       *egfx_wv_build_find_js (const char *query,
                                   bool backward,
                                   bool case_sensitive);

/* Static JS snippet clearing in-page find highlights and selection. */
const char *egfx_wv_find_clear_js (void);

/* Static JS snippet toggling HTMLMediaElement mute via `__egfxBridge'. */
const char *egfx_wv_set_muted_js (bool muted);

/* Static JS snippet dismissing active web focus on Escape / C-g.
   When DISPATCH_ESC is true, dispatches an Escape keydown/keyup (and closes
   an uncancelled native `<dialog open>') when a popup/menu/dialog is active
   before blurring the active element. */
const char *egfx_wv_escape_active_js (bool dispatch_esc);

/* Deterministic 64-bit FNV-1a hash of NUL-terminated string S (or offset
   basis when S is NULL/empty), used to cache compiled content rule lists. */
uint64_t    egfx_wv_fnv1a_64 (const char *s);

/* Per-WebView color-scheme policy (default scheme + host overrides).
   Resolved synchronously in native navigation hooks before first paint. */
typedef struct {
	char  default_scheme[16]; /* "dark", "light", or "auto" */
	char *overrides;          /* comma/newline-delimited "host=dark" pairs */
} egfx_wv_scheme_policy_t;

void        egfx_wv_scheme_policy_init (egfx_wv_scheme_policy_t *p);
void        egfx_wv_scheme_policy_free (egfx_wv_scheme_policy_t *p);
void        egfx_wv_scheme_policy_set (egfx_wv_scheme_policy_t *p,
                                       const char *default_scheme,
                                       const char *overrides);
bool        egfx_wv_url_scheme_key (const char *url, char *out, size_t out_cap);
const char *egfx_wv_scheme_policy_resolve (const egfx_wv_scheme_policy_t *p,
                                           const char *url);

/* Return true when URL is an interactive OAuth/SSO popup endpoint (e.g.,
   Google Identity Services, OAuth2 authorize, Apple/Microsoft/GitHub login)
   that requires a linked `window.opener` popup rather than a detached tab. */
bool        egfx_wv_is_auth_popup_url (const char *url);

/* Classify whether a new-window request should open as a linked native popup
   window (preserving `window.opener`, `postMessage`, and `window.close()`)
   instead of a detached Emacs browser tab. */
bool        egfx_wv_should_open_popup (const char *url,
                                       bool has_size,
                                       bool has_pos,
                                       bool show_toolbar,
                                       bool is_link_click);

/* Extract normalized lowercase host (without scheme, userinfo, port, or
   brackets) from an HTTP(S) URL or bare hostname / cookie domain. */
bool        egfx_wv_extract_host (const char *url_or_host,
                                  char *out, size_t out_cap);

/* Return true when CANDIDATE host/cookie-domain equals TARGET_DOMAIN or is
   a strict subdomain of it (leading dots and ASCII case ignored). */
bool        egfx_wv_domain_matches (const char *candidate,
                                    const char *target_domain);

#ifndef EGFX_WV_COOKIE_T_DEFINED
#define EGFX_WV_COOKIE_T_DEFINED
typedef struct {
	const char *name;
	const char *value;
	const char *domain;
	const char *path;
	double      expires;
	bool        secure;
	bool        http_only;
	const char *same_site;
} egfx_wv_cookie_t;
#endif

/* Parse `egfx:scroll:<sx>:<sy>[:<ratio>]' reported by the document-start JS
   scroll observer.  OUT_SX, OUT_SY, and OUT_RATIO may each be NULL. */
bool        egfx_wv_parse_scroll_message (const char *msg,
                                          int *out_sx,
                                          int *out_sy,
                                          double *out_ratio);

/* Parse record-separated (\x1e) / unit-separated (\x1f) cookie payload in
   place inside BUF (`name \x1f value \x1f domain \x1f path \x1f expires \x1f
   secure \x1f httpOnly \x1f sameSite') and allocate *OUT_ARR (caller frees). */
size_t      egfx_wv_parse_cookie_records (char *buf,
                                          egfx_wv_cookie_t **out_arr);

/* Lightweight growable buffer for building JSON arrays across OS backends. */
typedef struct {
	char  *buf;
	size_t len;
	size_t cap;
	bool   oom;
} egfx_wv_strbuf_t;

void        egfx_wv_sb_init (egfx_wv_strbuf_t *sb);
void        egfx_wv_sb_free (egfx_wv_strbuf_t *sb);
bool        egfx_wv_sb_append_n (egfx_wv_strbuf_t *sb, const char *s, size_t n);
bool        egfx_wv_sb_append (egfx_wv_strbuf_t *sb, const char *s);
bool        egfx_wv_sb_append_json_str (egfx_wv_strbuf_t *sb, const char *s);
bool        egfx_wv_sb_append_cookie_json (egfx_wv_strbuf_t *sb,
                                           bool *first,
                                           const char *name,
                                           const char *domain,
                                           const char *path,
                                           bool secure,
                                           bool http_only,
                                           bool session,
                                           double expires,
                                           size_t value_len);
bool        egfx_wv_sb_append_cookie_export_json (egfx_wv_strbuf_t *sb,
                                                  bool *first,
                                                  const char *name,
                                                  const char *value,
                                                  const char *domain,
                                                  const char *path,
                                                  bool secure,
                                                  bool http_only,
                                                  bool session,
                                                  double expires,
                                                  const char *same_site);

/* Return true when URI is an inline HTML data URI (`data:text/html;...' or
   `data:text/html,...', ASCII case-insensitive). */
bool        egfx_wv_is_data_html_uri (const char *uri);

/* Normalize a navigation URL against inline-HTML (`load_html' / WebView2
   `NavigateToString') state.  When *INLINE_HTML_NAV is true and URL is a
   synthetic `data:text/html[;,]...' URI, returns `"about:blank"' so Win32
   WebView2 matches WKWebView and WebKitGTK.  When URL is any non-blank,
   non-data-HTML URL (e.g. navigating away to https://...), clears
   *INLINE_HTML_NAV to false and returns URL unchanged. */
const char *egfx_wv_normalize_inline_nav_url (bool *inline_html_nav,
                                              const char *url);

/* -------------------------------------------------------------------------
   Cross-platform pure-C helpers shared across macOS, Linux, and Windows
   ------------------------------------------------------------------------- */

#ifndef EGFX_WV_CONFIG_T_DEFINED
#define EGFX_WV_CONFIG_T_DEFINED
typedef struct {
	const char *profile_dir;
	const char *download_dir;
	const char *user_agent;
	const char *proxy;
	const char *color_scheme;
	const char *color_scheme_default;
	const char *color_scheme_overrides;
	const char *bg_color;
	bool        emacs_file_chooser;
	bool        ephemeral;
} egfx_wv_config_t;
#endif

/* Parse structured newline-separated `key=value' init_args (or legacy bare
   `profile_dir' string) into *OUT using caller-supplied scratch buffers.
   When `color_scheme_overrides=' is present and OUT_OVERRIDES is non-NULL,
   allocates `*OUT_OVERRIDES' on the heap (caller frees). */
bool        egfx_wv_parse_init_args (const char *init_args,
                                     egfx_wv_config_t *out,
                                     char *prof_buf, size_t prof_cap,
                                     char *dl_buf, size_t dl_cap,
                                     char *ua_buf, size_t ua_cap,
                                     char *proxy_buf, size_t proxy_cap,
                                     char *scheme_buf, size_t scheme_cap,
                                     char *def_scheme_buf, size_t def_scheme_cap,
                                     char *bg_buf, size_t bg_cap,
                                     char **out_overrides);

/* Clamp WebView zoom factor into `[0.25, 5.0]' (returning `1.0' on NaN). */
double      egfx_wv_clamp_zoom (double zoom);

/* Parse `#RRGGBB' or `RRGGBB' (with optional surrounding ASCII whitespace).
   OUT_U8 (`0..255'), OUT_F64 (`0.0..1.0'), and OUT_NORM_HEX (`"#rrggbb"')
   are each optional and may be NULL. */
bool        egfx_wv_parse_hex_rgb (const char *hex,
                                   uint8_t out_u8[3],
                                   double out_f64[3],
                                   char out_norm_hex[8]);

/* Resolve effective WebView backdrop RGB from optional custom background
   color (`HAS_CUSTOM' + `CUSTOM_U8') or `SCHEME' (`"dark"' -> `#181a1b',
   `"light"' -> `#ffffff').  When neither custom color nor explicit dark/light
   scheme applies, uses `#ffffff' if FALLBACK_LIGHT is true, or returns false
   when the OS should use its native automatic system backdrop. */
bool        egfx_wv_resolve_bg_rgb (bool has_custom,
                                    const uint8_t custom_u8[3],
                                    const char *scheme,
                                    bool fallback_light,
                                    uint8_t out_u8[3],
                                    double out_f64[3],
                                    char out_norm_hex[8]);

/* Browsing-data category bitmask parsed from `types_csv'. */
enum {
	EGFX_WV_CLEAR_COOKIES = 1u << 0,
	EGFX_WV_CLEAR_CACHE   = 1u << 1,
	EGFX_WV_CLEAR_STORAGE = 1u << 2,
	EGFX_WV_CLEAR_ALL     = 1u << 3
};

/* Parse comma-separated clear-data categories (`"all"', `"cookies"',
   `"cache"', `"storage"'; NULL or empty defaults to all categories). */
uint32_t    egfx_wv_parse_clear_types (const char *types_csv);

typedef enum {
	EGFX_WV_PROXY_NONE = 0,
	EGFX_WV_PROXY_DIRECT,
	EGFX_WV_PROXY_HTTP,
	EGFX_WV_PROXY_HTTPS,
	EGFX_WV_PROXY_SOCKS5
} egfx_wv_proxy_mode_t;

typedef struct {
	egfx_wv_proxy_mode_t mode;
	bool                 remote_dns; /* true for socks5h:// */
	char                 host[256];  /* unbracketed host / IPv6 literal */
	uint16_t             port;
	char                 port_str[8];
	char                 username[128];
	char                 password[128];
	char                 normalized_uri[512]; /* socks5h:// -> socks5:// */
	char                 chromium_args[600];  /* --no-proxy-server / --proxy-server=... */
} egfx_wv_proxy_spec_t;

/* Parse and normalize a proxy specification (`"direct"', `http://...',
   `https://...', `socks5://...', `socks5h://...', or bare `host:port'). */
bool        egfx_wv_parse_proxy (const char *raw_proxy,
                                 egfx_wv_proxy_spec_t *out);

/* Full-page screenshot probe & metrics helpers shared across OS backends. */
const char *egfx_wv_fullpage_probe_js (void);
bool        egfx_wv_parse_fullpage_metrics (const char *json,
                                            double zoom,
                                            double fallback_w,
                                            double fallback_h,
                                            double max_w,
                                            double max_h,
                                            double *out_w,
                                            double *out_h,
                                            double *out_sx,
                                            double *out_sy,
                                            bool *out_scrolled);
bool        egfx_wv_parse_cdp_box (const char *json,
                                   const char *key,
                                   double max_dim,
                                   double *out_w,
                                   double *out_h);
void        egfx_wv_format_scroll_restore_js (double sx,
                                              double sy,
                                              char *out,
                                              size_t cap);

/* Unquote a JSON-encoded `eval-js' result (e.g. WebView2 `ExecuteScript'
   returning `"\"hello\\n\""', surrogate pairs `"\"\\uD83D\\uDE00\""', or
   `"null"'/`"undefined"' -> `""').  Returns a malloc'd UTF-8 string on
   match, or NULL when RAW is a non-string JSON value (number/object/array)
   that should be forwarded as-is. */
char       *egfx_wv_decode_json_js_result (const char *raw);

/* Decode standard or URL-safe Base64 payload into a newly allocated byte
   buffer (caller frees) and store decoded byte length in *OUT_LEN. */
uint8_t    *egfx_wv_decode_base64 (const char *b64,
                                   size_t b64_len,
                                   size_t *out_len);

void        egfx_wv_set_last_error (const char *msg);
const char *egfx_wv_get_last_error (void);

/* Normalize a UTF-8 filesystem path for Win32 / WebView2 APIs in place:
   convert `/' to `\', and collapse redundant interior backslashes while
   preserving a leading UNC (`\\server\share') or extended-length (`\\?\')
   prefix. */
void        egfx_wv_normalize_win32_path (char *path);

/* Create any missing parent directories for FILE_PATH (UTF-8 aware on Win32). */
void        egfx_wv_ensure_parent_dir (const char *file_path);

/* Human-readable label and cancel classification for WebView2
   COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON values (0..29). */
const char *egfx_wv_win32_download_interrupt_reason_name (int reason);
bool        egfx_wv_win32_download_reason_is_cancel (int reason);

#ifdef __cplusplus
}
#endif

#endif /* EGFX_WEBVIEW_COMMON_H */
