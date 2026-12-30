/* egfx_text_macos.m --- Native CoreText glyph & ImageIO picture decoders  -*- objc -*-

   Pure CoreText + CoreGraphics + ImageIO (zero AppKit/NSWindow dependency,
   safe to invoke on both the Emacs main thread for measurement and the GPU
   render thread for rasterization).  Supports font weight/italic/underline/
   strikethrough and full-color Emoji preservation.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_providers_internal.h"

/* Thread-safe LRU cache for resolved CoreText multi-font cascade instances. */
#define EGFX_CT_FONT_CACHE_CAP 32

typedef struct {
	bool used;
	char family[EGFX_FONT_SPEC_CAP];
	float size_px;
	uint32_t flags;
	uint64_t tick;
	CTFontRef font;
	CTFontRef cjk_font;
} egfx_ct_font_entry_t;

static pthread_mutex_t g_ct_font_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_ct_font_entry_t g_ct_font_cache[EGFX_CT_FONT_CACHE_CAP];
static uint64_t g_ct_font_clock = 0;

static double
egfx_ct_weight_for_flags (uint32_t style_flags)
{
	if (style_flags & EGFX_TEXT_BOLD)
		return 0.40;
	if (style_flags & EGFX_TEXT_SEMIBOLD)
		return 0.23;
	return 0.0;
}

static CFDictionaryRef
egfx_ct_make_traits_dict (uint32_t style_flags, bool include_italic, bool include_weight)
{
	CFMutableDictionaryRef tr = CFDictionaryCreateMutable(
		kCFAllocatorDefault, 2,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	if (!tr)
		return NULL;
	if (include_weight && (style_flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD))) {
		double wt = egfx_ct_weight_for_flags(style_flags);
		CFNumberRef wnum = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &wt);
		if (wnum) {
			CFDictionarySetValue(tr, kCTFontWeightTrait, wnum);
			CFRelease(wnum);
		}
	}
	if (include_italic && (style_flags & EGFX_TEXT_ITALIC)) {
		uint32_t raw_traits = (uint32_t) kCTFontTraitItalic;
		CFNumberRef inum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &raw_traits);
		if (inum) {
			CFDictionarySetValue(tr, kCTFontSymbolicTrait, inum);
			CFRelease(inum);
		}
	}
	if (CFDictionaryGetCount(tr) == 0) {
		CFRelease(tr);
		return NULL;
	}
	return tr;
}

static CFArrayRef
egfx_ct_make_tabular_features (void)
{
	int ftype = kNumberSpacingType;
	int fsel  = kMonospacedNumbersSelector;
	CFNumberRef n_type = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &ftype);
	CFNumberRef n_sel  = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fsel);
	if (!n_type || !n_sel) {
		if (n_type) CFRelease(n_type);
		if (n_sel) CFRelease(n_sel);
		return NULL;
	}
	CFDictionaryRef entry = CFDictionaryCreate(
		kCFAllocatorDefault,
		(const void *[]) { kCTFontFeatureTypeIdentifierKey, kCTFontFeatureSelectorIdentifierKey },
		(const void *[]) { n_type, n_sel }, 2,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	CFRelease(n_type);
	CFRelease(n_sel);
	if (!entry)
		return NULL;
	CFArrayRef arr = CFArrayCreate(
		kCFAllocatorDefault, (const void *[]) { entry }, 1, &kCFTypeArrayCallBacks);
	CFRelease(entry);
	return arr;
}

static CTFontRef
egfx_ct_apply_system_style (CTFontRef base, CGFloat pt, uint32_t style_flags, bool tabular)
{
	if (!base)
		return NULL;
	bool has_wt = (style_flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD)) != 0;
	if (has_wt || tabular) {
		CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
			kCFAllocatorDefault, 2,
			&kCFTypeDictionaryKeyCallBacks,
			&kCFTypeDictionaryValueCallBacks);
		if (attrs) {
			if (has_wt) {
				CFDictionaryRef tr = egfx_ct_make_traits_dict(style_flags, false, true);
				if (tr) {
					CFDictionarySetValue(attrs, kCTFontTraitsAttribute, tr);
					CFRelease(tr);
				}
			}
			if (tabular) {
				CFArrayRef feats = egfx_ct_make_tabular_features();
				if (feats) {
					CFDictionarySetValue(attrs, kCTFontFeatureSettingsAttribute, feats);
					CFRelease(feats);
				}
			}
			CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(attrs);
			CFRelease(attrs);
			if (desc) {
				CTFontRef styled = CTFontCreateCopyWithAttributes(base, pt, NULL, desc);
				CFRelease(desc);
				if (styled) {
					CFRelease(base);
					base = styled;
				}
			}
		}
	}
	if (style_flags & EGFX_TEXT_ITALIC) {
		CTFontRef it = CTFontCreateCopyWithSymbolicTraits(
			base, pt, NULL, kCTFontTraitItalic, kCTFontTraitItalic);
		if (it) {
			CFRelease(base);
			base = it;
		}
	}
	return base;
}

static CTFontRef
egfx_ct_match_family (const char *name, CGFloat pt, uint32_t style_flags)
{
	if (!name || !name[0])
		return NULL;
	CFStringRef fname = CFStringCreateWithCString(
		kCFAllocatorDefault, name, kCFStringEncodingUTF8);
	if (!fname)
		return NULL;

	CTFontDescriptorRef matched = NULL;
	bool want_wt = (style_flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD)) != 0;
	bool want_it = (style_flags & EGFX_TEXT_ITALIC) != 0;

	/* Attempt 1: family + weight + italic; fallback drops italic, then weight. */
	for (int pass = 0; pass < 3 && !matched; pass++) {
		bool use_it = (pass == 0) && want_it;
		bool use_wt = (pass <= 1) && want_wt;
		if (pass == 1 && !want_it)
			continue;
		if (pass == 2 && !want_wt && !want_it)
			continue;
		CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
			kCFAllocatorDefault, 2,
			&kCFTypeDictionaryKeyCallBacks,
			&kCFTypeDictionaryValueCallBacks);
		if (!attrs)
			break;
		CFDictionarySetValue(attrs, kCTFontFamilyNameAttribute, fname);
		CFDictionaryRef tr = egfx_ct_make_traits_dict(style_flags, use_it, use_wt);
		if (tr) {
			CFDictionarySetValue(attrs, kCTFontTraitsAttribute, tr);
			CFRelease(tr);
		}
		CTFontDescriptorRef req = CTFontDescriptorCreateWithAttributes(attrs);
		CFRelease(attrs);
		if (req) {
			matched = CTFontDescriptorCreateMatchingFontDescriptor(req, NULL);
			CFRelease(req);
		}
	}

	/* Attempt 2: exact PostScript / full font name match. */
	if (!matched) {
		CFDictionaryRef attrs = CFDictionaryCreate(
			kCFAllocatorDefault,
			(const void *[]) { kCTFontNameAttribute },
			(const void *[]) { fname }, 1,
			&kCFTypeDictionaryKeyCallBacks,
			&kCFTypeDictionaryValueCallBacks);
		if (attrs) {
			CTFontDescriptorRef req = CTFontDescriptorCreateWithAttributes(attrs);
			CFRelease(attrs);
			if (req) {
				matched = CTFontDescriptorCreateMatchingFontDescriptor(req, NULL);
				CFRelease(req);
			}
		}
	}
	CFRelease(fname);
	if (!matched)
		return NULL;

	CTFontRef font = CTFontCreateWithFontDescriptor(matched, pt, NULL);
	CFRelease(matched);
	if (!font)
		return NULL;

	/* Apply symbolic traits if the matched face did not already carry them. */
	CTFontSymbolicTraits cur_tr = CTFontGetSymbolicTraits(font);
	if (want_it && !(cur_tr & kCTFontTraitItalic)) {
		CTFontRef it = CTFontCreateCopyWithSymbolicTraits(
			font, pt, NULL, kCTFontTraitItalic, kCTFontTraitItalic);
		if (it) {
			CFRelease(font);
			font = it;
		}
	}
	if ((style_flags & EGFX_TEXT_BOLD) && !(cur_tr & kCTFontTraitBold)) {
		CTFontRef bd = CTFontCreateCopyWithSymbolicTraits(
			font, pt, NULL, kCTFontTraitBold, kCTFontTraitBold);
		if (bd) {
			CFRelease(font);
			font = bd;
		}
	}
	return font;
}

static CTFontDescriptorRef
egfx_ct_make_cascade_desc (const char *name, CGFloat pt, uint32_t style_flags)
{
	if (!name || !name[0])
		return NULL;
	CFStringRef fname = CFStringCreateWithCString(
		kCFAllocatorDefault, name, kCFStringEncodingUTF8);
	if (!fname)
		return NULL;
	CFNumberRef size_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberCGFloatType, &pt);
	CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
		kCFAllocatorDefault, 4,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(attrs, kCTFontFamilyNameAttribute, fname);
	if (size_num) {
		CFDictionarySetValue(attrs, kCTFontSizeAttribute, size_num);
		CFRelease(size_num);
	}
	CFDictionaryRef tr = egfx_ct_make_traits_dict(style_flags, true, true);
	if (tr) {
		CFDictionarySetValue(attrs, kCTFontTraitsAttribute, tr);
		CFRelease(tr);
	}
	CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(attrs);
	CFRelease(attrs);
	CFRelease(fname);
	return desc;
}

static bool
egfx_ct_is_apple_ui_sans (const char *name)
{
	return name && (strcmp(name, "-apple-system") == 0 ||
	                strcmp(name, "BlinkMacSystemFont") == 0 ||
	                strcmp(name, ".AppleSystemUIFont") == 0 ||
	                strcmp(name, "SF Pro") == 0 ||
	                strcmp(name, "SF Pro Text") == 0 ||
	                strcmp(name, "SF Pro Display") == 0);
}

static bool
egfx_ct_is_apple_ui_mono (const char *name)
{
	return name && (strcmp(name, "SF Mono") == 0 ||
	                strcmp(name, ".AppleSystemUIFontMonospaced") == 0);
}

static CTFontRef
egfx_ct_resolve_candidate (const char *cand, CGFloat cpt, uint32_t style_flags)
{
	if (!cand || !cand[0])
		return NULL;
	if (egfx_font_is_tabular_alias(cand)) {
		CTFontRef f = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, cpt, NULL);
		return egfx_ct_apply_system_style(f, cpt, style_flags, true);
	}
	if (egfx_font_is_sans_alias(cand) || egfx_ct_is_apple_ui_sans(cand)) {
		CTFontRef f = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, cpt, NULL);
		return egfx_ct_apply_system_style(f, cpt, style_flags, false);
	}
	if (egfx_font_is_mono_alias(cand) || egfx_ct_is_apple_ui_mono(cand)) {
		CTFontRef f = egfx_ct_match_family(".AppleSystemUIFontMonospaced", cpt, style_flags);
		if (!f) {
			f = CTFontCreateUIFontForLanguage(kCTFontUIFontUserFixedPitch, cpt, NULL);
			f = egfx_ct_apply_system_style(f, cpt, style_flags, false);
		}
		return f;
	}
	return egfx_ct_match_family(cand, cpt, style_flags);
}

static bool
egfx_ct_font_has_han (CTFontRef font)
{
	if (!font)
		return false;
	UniChar probe = 0x4E2Du; /* '中' */
	CGGlyph glyph = 0;
	return CTFontGetGlyphsForCharacters(font, &probe, &glyph, 1) && glyph != 0;
}

static CTFontRef
egfx_ct_attach_cascades (CTFontRef base, CGFloat base_pt,
                         const egfx_font_entry_t *stack, int fb_start,
                         int nstack, uint32_t style_flags)
{
	if (!base || nstack <= fb_start)
		return base;
	CFMutableArrayRef cascades = CFArrayCreateMutable(
		kCFAllocatorDefault, nstack - fb_start, &kCFTypeArrayCallBacks);
	if (!cascades)
		return base;
	for (int i = fb_start; i < nstack; i++) {
		const char *cname = stack[i].name;
		if (egfx_ct_is_apple_ui_sans(cname) || egfx_font_is_sans_alias(cname))
			cname = ".AppleSystemUIFont";
		else if (egfx_ct_is_apple_ui_mono(cname) || egfx_font_is_mono_alias(cname))
			cname = ".AppleSystemUIFontMonospaced";
		CTFontDescriptorRef cd = egfx_ct_make_cascade_desc(
			cname, base_pt, style_flags);
		if (cd) {
			CFArrayAppendValue(cascades, cd);
			CFRelease(cd);
		}
	}
	if (CFArrayGetCount(cascades) > 0) {
		CFDictionaryRef attr = CFDictionaryCreate(
			kCFAllocatorDefault,
			(const void *[]) { kCTFontCascadeListAttribute },
			(const void *[]) { cascades }, 1,
			&kCFTypeDictionaryKeyCallBacks,
			&kCFTypeDictionaryValueCallBacks);
		if (attr) {
			CTFontDescriptorRef cdesc = CTFontDescriptorCreateWithAttributes(attr);
			if (cdesc) {
				CTFontRef with_fb = CTFontCreateCopyWithAttributes(
					base, base_pt, NULL, cdesc);
				if (with_fb) {
					CFRelease(base);
					base = with_fb;
				}
				CFRelease(cdesc);
			}
			CFRelease(attr);
		}
	}
	CFRelease(cascades);
	return base;
}

static bool
egfx_ct_get_fonts (const char *family, float size_px, uint32_t flags,
                   CTFontRef *out_font, CTFontRef *out_cjk_font)
{
	float sz = size_px > 4.0f ? size_px : 4.0f;
	uint32_t style_flags = flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD | EGFX_TEXT_ITALIC);
	const char *fam_key = (family && family[0]) ? family : "";
	if (out_font) *out_font = NULL;
	if (out_cjk_font) *out_cjk_font = NULL;

	pthread_mutex_lock(&g_ct_font_mu);
	g_ct_font_clock++;
	for (int i = 0; i < EGFX_CT_FONT_CACHE_CAP; i++) {
		egfx_ct_font_entry_t *e = &g_ct_font_cache[i];
		if (e->used && e->flags == style_flags &&
		    fabsf(e->size_px - sz) < 0.01f &&
		    strcmp(e->family, fam_key) == 0) {
			e->tick = g_ct_font_clock;
			if (out_font && e->font)
				*out_font = (CTFontRef) CFRetain(e->font);
			if (out_cjk_font && e->cjk_font)
				*out_cjk_font = (CTFontRef) CFRetain(e->cjk_font);
			pthread_mutex_unlock(&g_ct_font_mu);
			return out_font && *out_font != NULL;
		}
	}
	pthread_mutex_unlock(&g_ct_font_mu);

	CGFloat pt = (CGFloat) sz;
	CTFontRef base = NULL;
	egfx_font_entry_t stack[EGFX_FONT_STACK_MAX];
	int nstack = egfx_font_stack_parse(fam_key, stack, EGFX_FONT_STACK_MAX);
	int primary_idx = -1;
	float primary_scale = 1.0f;

	for (int i = 0; i < nstack && !base; i++) {
		const char *cand = stack[i].name;
		if (!cand[0])
			continue;
		CGFloat cpt = pt * stack[i].scale;
		base = egfx_ct_resolve_candidate(cand, cpt, style_flags);
		if (base) {
			primary_idx = i;
			primary_scale = stack[i].scale;
		}
	}

	if (!base) {
		primary_scale = (nstack > 0) ? stack[0].scale : 1.0f;
		base = CTFontCreateUIFontForLanguage(
			kCTFontUIFontSystem, pt * primary_scale, NULL);
		base = egfx_ct_apply_system_style(base, pt * primary_scale, style_flags, false);
	}
	if (!base)
		return false;

	bool base_has_han = egfx_ct_font_has_han(base);

	/* CoreText ignores kCTFontSizeAttribute inside kCTFontCascadeListAttribute.
	   When the first installed CJK fallback carries an explicit optical `@scale'
	   (e.g. `LXGW WenKai@1.05'), pre-build a scaled `cjk_font' so mixed Latin/CJK
	   lines shape CJK runs at their exact optical size. */
	int fb_start = (primary_idx >= 0) ? (primary_idx + 1) : 1;
	CTFontRef cjk_font = NULL;
	if (!base_has_han && nstack > fb_start) {
		for (int i = fb_start; i < nstack; i++) {
			CGFloat cpt = pt * stack[i].scale;
			CTFontRef cand_f = egfx_ct_resolve_candidate(stack[i].name, cpt, style_flags);
			if (!cand_f)
				continue;
			if (egfx_ct_font_has_han(cand_f)) {
				if (fabsf(stack[i].scale - primary_scale) > 0.01f) {
					cjk_font = egfx_ct_attach_cascades(
						cand_f, cpt, stack, i + 1, nstack, style_flags);
				} else {
					CFRelease(cand_f);
				}
				break;
			}
			CFRelease(cand_f);
		}
	}

	/* Attach remaining comma-separated fallback families via CoreText cascade
	   list so mixed Latin/CJK/Emoji shape cleanly in one CTLine pass. */
	base = egfx_ct_attach_cascades(
		base, pt * primary_scale, stack, fb_start, nstack, style_flags);

	pthread_mutex_lock(&g_ct_font_mu);
	int victim = 0;
	uint64_t oldest = UINT64_MAX;
	for (int i = 0; i < EGFX_CT_FONT_CACHE_CAP; i++) {
		if (!g_ct_font_cache[i].used) {
			victim = i;
			break;
		}
		if (g_ct_font_cache[i].tick < oldest) {
			oldest = g_ct_font_cache[i].tick;
			victim = i;
		}
	}
	egfx_ct_font_entry_t *slot = &g_ct_font_cache[victim];
	if (slot->used) {
		if (slot->font) CFRelease(slot->font);
		if (slot->cjk_font) CFRelease(slot->cjk_font);
	}
	slot->used = true;
	strncpy(slot->family, fam_key, sizeof(slot->family) - 1);
	slot->family[sizeof(slot->family) - 1] = '\0';
	slot->size_px = sz;
	slot->flags = style_flags;
	slot->tick = ++g_ct_font_clock;
	slot->font = (CTFontRef) CFRetain(base);
	slot->cjk_font = cjk_font ? (CTFontRef) CFRetain(cjk_font) : NULL;
	pthread_mutex_unlock(&g_ct_font_mu);

	if (out_font)
		*out_font = base;
	else
		CFRelease(base);
	if (out_cjk_font)
		*out_cjk_font = cjk_font;
	else if (cjk_font)
		CFRelease(cjk_font);
	return true;
}

static bool
egfx_ct_is_cjk_bmp (UniChar ch)
{
	return (ch >= 0x2E80u && ch <= 0x9FFFu)
		|| (ch >= 0xAC00u && ch <= 0xD7AFu)
		|| (ch >= 0xF900u && ch <= 0xFAFFu)
		|| (ch >= 0xFE30u && ch <= 0xFE4Fu)
		|| (ch >= 0xFF00u && ch <= 0xFFEFu);
}

static bool
egfx_ct_utf8_has_non_ascii (const char *utf8)
{
	for (const unsigned char *p = (const unsigned char *) utf8; *p; p++) {
		if (*p >= 0x80u)
			return true;
	}
	return false;
}

static CTLineRef
egfx_ct_create_line (const char *utf8, float size_px, const char *family, uint32_t flags)
{
	if (!utf8 || !utf8[0])
		return NULL;
	CFStringRef str = CFStringCreateWithCString(
		kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
	if (!str)
		return NULL;
	CTFontRef font = NULL;
	CTFontRef cjk_font = NULL;
	if (!egfx_ct_get_fonts(family, size_px, flags, &font, &cjk_font) || !font) {
		if (cjk_font) CFRelease(cjk_font);
		CFRelease(str);
		return NULL;
	}
	const void *keys[] = {
		kCTFontAttributeName,
		kCTForegroundColorFromContextAttributeName
	};
	const void *vals[] = {
		font,
		kCFBooleanTrue
	};
	CFDictionaryRef attrs = CFDictionaryCreate(
		kCFAllocatorDefault, keys, vals, 2,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	CTLineRef line = NULL;
	if (attrs) {
		if (cjk_font && egfx_ct_utf8_has_non_ascii(utf8)) {
			CFIndex len = CFStringGetLength(str);
			CFMutableAttributedStringRef mastr =
				CFAttributedStringCreateMutable(kCFAllocatorDefault, len);
			if (mastr) {
				CFAttributedStringReplaceString(mastr, CFRangeMake(0, 0), str);
				CFAttributedStringSetAttributes(
					mastr, CFRangeMake(0, len), attrs, false);
				CFIndex i = 0;
				while (i < len) {
					UniChar ch = CFStringGetCharacterAtIndex(str, i);
					if (egfx_ct_is_cjk_bmp(ch) ||
					    (ch >= 0xD840u && ch <= 0xD884u && i + 1 < len)) {
						CFIndex start = i;
						while (i < len) {
							UniChar c2 = CFStringGetCharacterAtIndex(str, i);
							if (egfx_ct_is_cjk_bmp(c2)) {
								i++;
							} else if (c2 >= 0xD840u && c2 <= 0xD884u && i + 1 < len) {
								i += 2;
							} else {
								break;
							}
						}
						CFAttributedStringSetAttribute(
							mastr, CFRangeMake(start, i - start),
							kCTFontAttributeName, cjk_font);
					} else {
						i++;
					}
				}
				line = CTLineCreateWithAttributedString(mastr);
				CFRelease(mastr);
			}
		} else {
			CFAttributedStringRef astr = CFAttributedStringCreate(
				kCFAllocatorDefault, str, attrs);
			if (astr) {
				line = CTLineCreateWithAttributedString(astr);
				CFRelease(astr);
			}
		}
		CFRelease(attrs);
	}
	CFRelease(font);
	if (cjk_font) CFRelease(cjk_font);
	CFRelease(str);
	return line;
}

static bool
egfx_ct_font_needs_synthetic_bold (CTFontRef rf)
{
	if (!rf)
		return false;
	CTFontSymbolicTraits sym = CTFontGetSymbolicTraits(rf);
	if (sym & (kCTFontTraitBold | kCTFontTraitColorGlyphs))
		return false;
	bool heavy = false;
	CFDictionaryRef tr = CTFontCopyTraits(rf);
	if (tr) {
		CFNumberRef wn = CFDictionaryGetValue(tr, kCTFontWeightTrait);
		double wt = 0.0;
		if (wn && CFNumberGetValue(wn, kCFNumberDoubleType, &wt) && wt >= 0.12)
			heavy = true;
		CFRelease(tr);
	}
	return !heavy;
}

static void
egfx_ct_draw_line (CTLineRef line, CGContextRef cg, float size_px, uint32_t flags)
{
	if (!(flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD))) {
		CTLineDraw(line, cg);
		return;
	}
	CFArrayRef runs = CTLineGetGlyphRuns(line);
	CFIndex nruns = runs ? CFArrayGetCount(runs) : 0;
	bool any_synth = false;
	for (CFIndex i = 0; i < nruns; i++) {
		CTRunRef run = (CTRunRef) CFArrayGetValueAtIndex(runs, i);
		CFDictionaryRef rattrs = run ? CTRunGetAttributes(run) : NULL;
		CTFontRef rf = rattrs
			? (CTFontRef) CFDictionaryGetValue(rattrs, kCTFontAttributeName)
			: NULL;
		if (egfx_ct_font_needs_synthetic_bold(rf)) {
			any_synth = true;
			break;
		}
	}
	if (!any_synth) {
		CTLineDraw(line, cg);
		return;
	}
	CGFloat sb_w = (CGFloat) (size_px * ((flags & EGFX_TEXT_BOLD) ? 0.036f : 0.024f));
	CGContextSetLineJoin(cg, kCGLineJoinRound);
	for (CFIndex i = 0; i < nruns; i++) {
		CTRunRef run = (CTRunRef) CFArrayGetValueAtIndex(runs, i);
		CFDictionaryRef rattrs = run ? CTRunGetAttributes(run) : NULL;
		CTFontRef rf = rattrs
			? (CTFontRef) CFDictionaryGetValue(rattrs, kCTFontAttributeName)
			: NULL;
		CGContextSetTextPosition(cg, 0.0, 0.0);
		if (egfx_ct_font_needs_synthetic_bold(rf)) {
			CGContextSetLineWidth(cg, sb_w);
			CGContextSetTextDrawingMode(cg, kCGTextFillStroke);
		} else {
			CGContextSetTextDrawingMode(cg, kCGTextFill);
		}
		CTRunDraw(run, cg, CFRangeMake(0, 0));
	}
	CGContextSetTextDrawingMode(cg, kCGTextFill);
}

bool
egfx_text_font_available (const char *family)
{
	if (!family || !family[0])
		return false;
	if (egfx_font_is_mono_alias(family)
	    || egfx_font_is_serif_alias(family)
	    || egfx_font_is_sans_alias(family)
	    || strcmp(family, "PingFang SC") == 0)
		return true;
	static pthread_mutex_t s_fam_mu = PTHREAD_MUTEX_INITIALIZER;
	static CFSetRef s_fam_set = NULL;
	static bool s_fam_init = false;
	pthread_mutex_lock(&s_fam_mu);
	if (!s_fam_init) {
		s_fam_init = true;
		CFArrayRef arr = CTFontManagerCopyAvailableFontFamilyNames();
		if (arr) {
			CFIndex n = CFArrayGetCount(arr);
			CFMutableSetRef mset = CFSetCreateMutable(
				kCFAllocatorDefault, n, &kCFTypeSetCallBacks);
			if (mset) {
				for (CFIndex i = 0; i < n; i++) {
					CFStringRef s = (CFStringRef) CFArrayGetValueAtIndex(arr, i);
					if (s) {
						CFMutableStringRef low = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, s);
						if (low) {
							CFStringLowercase(low, NULL);
							CFSetAddValue(mset, low);
							CFRelease(low);
						}
					}
				}
				s_fam_set = mset;
			}
			CFRelease(arr);
		}
	}
	CFSetRef fset = s_fam_set;
	pthread_mutex_unlock(&s_fam_mu);

	CFStringRef q = CFStringCreateWithCString(kCFAllocatorDefault, family, kCFStringEncodingUTF8);
	if (!q)
		return false;
	CFMutableStringRef qlow = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, q);
	CFRelease(q);
	if (!qlow)
		return false;
	CFStringLowercase(qlow, NULL);
	bool found = fset ? (CFSetContainsValue(fset, qlow) != 0) : false;
	CFRelease(qlow);
	return found;
}

bool
egfx_text_measure (const char *utf8, float size_px, const char *family,
                   uint32_t flags, float *out_w, float *out_h,
                   float *out_ascent, float *out_descent)
{
	if (!utf8 || !utf8[0]) {
		if (out_w) *out_w = 0.0f;
		if (out_h) *out_h = size_px > 4.0f ? size_px * 1.25f : 5.0f;
		if (out_ascent) *out_ascent = size_px * 0.95f;
		if (out_descent) *out_descent = size_px * 0.30f;
		return true;
	}
	CTLineRef line = egfx_ct_create_line(utf8, size_px, family, flags);
	if (!line)
		return false;
	CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
	double typo_w = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
	CFRelease(line);
	if (out_w) *out_w = (float) (typo_w > 0.0 ? typo_w : 0.0);
	if (out_h) *out_h = (float) (ascent + descent + leading);
	if (out_ascent) *out_ascent = (float) ascent;
	if (out_descent) *out_descent = (float) descent;
	return true;
}

bool
egfx_text_rasterize_glyph (const char *utf8, float size_px, float scale,
                           const char *family, uint32_t flags, const float *fg_rgb,
                           uint8_t **out_rgba, int *out_w, int *out_h,
                           bool *out_is_color,
                           egfx_text_glyph_metrics_t *out_metrics)
{
	if (!utf8 || !utf8[0] || !out_rgba || !out_w || !out_h)
		return false;
	if (out_is_color) *out_is_color = false;
	if (out_metrics) memset(out_metrics, 0, sizeof *out_metrics);

	double sc = (scale > 0.25f) ? (double) scale : 1.0;

	/* Shape at logical `size_px' so optical-size fonts (e.g. macOS SF Pro)
	   select the Text optical master and match `egfx_text_measure' 1:1, then
	   rasterize at full physical resolution via CGContextScaleCTM(sc, sc). */
	CTLineRef line = egfx_ct_create_line(utf8, size_px, family, flags);
	if (!line)
		return false;

	CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
	double typo_w = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
	CGRect opt = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseOpticalBounds);

	double pad = 2.0;
	double left_extra = opt.origin.x < 0.0 ? (double) (-opt.origin.x) : 0.0;
	double max_w = typo_w > (double) (opt.origin.x + opt.size.width)
		? typo_w : (double) (opt.origin.x + opt.size.width);
	int w = (int) ceil((left_extra + max_w) * sc + pad * 2.0);
	int h = (int) ceil((double) (ascent + descent) * sc + pad * 2.0);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	uint8_t *buf = calloc((size_t) w * (size_t) h * 4u, 1);
	if (!buf) {
		CFRelease(line);
		return false;
	}

	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	if (!cs)
		cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(
		buf, (size_t) w, (size_t) h, 8, (size_t) w * 4u, cs,
		kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	CGColorSpaceRelease(cs);

	if (!cg) {
		free(buf);
		CFRelease(line);
		return false;
	}

	CGContextSetAllowsAntialiasing(cg, true);
	CGContextSetShouldAntialias(cg, true);
	CGContextSetShouldSmoothFonts(cg, false);
	CGContextSetAllowsFontSubpixelPositioning(cg, true);
	CGContextSetShouldSubpixelPositionFonts(cg, true);
	CGContextSetAllowsFontSubpixelQuantization(cg, false);
	CGFloat fr = fg_rgb ? (CGFloat) fg_rgb[0] : 1.0;
	CGFloat fg = fg_rgb ? (CGFloat) fg_rgb[1] : 1.0;
	CGFloat fb = fg_rgb ? (CGFloat) fg_rgb[2] : 1.0;
	CGContextSetRGBFillColor(cg, fr, fg, fb, 1.0);
	CGContextSetRGBStrokeColor(cg, fr, fg, fb, 1.0);
	CGFloat base_y = (CGFloat) (ceil((double) descent * sc) + pad);
	CGContextTranslateCTM(cg, (CGFloat) (pad + left_extra * sc), base_y);
	CGContextScaleCTM(cg, (CGFloat) sc, (CGFloat) sc);
	CGContextSetTextMatrix(cg, CGAffineTransformIdentity);
	CGContextSetTextPosition(cg, 0.0, 0.0);
	egfx_ct_draw_line(line, cg, size_px, flags);

	CGFloat thick = (CGFloat) (size_px >= 18.0f ? 1.5f : 1.0f);
	if (flags & EGFX_TEXT_UNDERLINE) {
		CGFloat uy = -(CGFloat) fmax(1.2, descent * 0.45);
		CGContextFillRect(cg, CGRectMake(0.0, uy, (CGFloat) typo_w, thick));
	}
	if (flags & EGFX_TEXT_STRIKE) {
		CGFloat sy = (CGFloat) (ascent * 0.34);
		CGContextFillRect(cg, CGRectMake(0.0, sy, (CGFloat) typo_w, thick));
	}

	CGContextRelease(cg);
	CFRelease(line);

	egfx_text_finalize_pixels(buf, w, h, false, true, fg_rgb, out_is_color);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	if (out_metrics) {
		double btop = (double) h - (double) base_y;
		out_metrics->baseline_from_top_px = (float) btop;
		out_metrics->left_origin_px = (float) (pad + left_extra * sc);
		out_metrics->advance_px = (float) (typo_w * sc);
		out_metrics->top_origin_px = (float) (btop - (double) ascent * sc);
		out_metrics->em_height_px = (float) ((double) (ascent + descent) * sc);
	}
	return true;
}

bool
egfx_text_rasterize_ex (const char *utf8, float size_px, float scale,
                        const char *family, uint32_t flags, const float *fg_rgb,
                        uint8_t **out_rgba, int *out_w, int *out_h,
                        bool *out_is_color)
{
	return egfx_text_rasterize_glyph(utf8, size_px, scale, family, flags, fg_rgb,
	                                 out_rgba, out_w, out_h, out_is_color, NULL);
}

bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!path || !path[0] || !out_rgba || !out_w || !out_h)
		return false;

	CFURLRef url = CFURLCreateFromFileSystemRepresentation(
		kCFAllocatorDefault, (const UInt8 *) path, (CFIndex) strlen(path), false);
	if (!url)
		return false;
	CGImageSourceRef src = CGImageSourceCreateWithURL(url, NULL);
	CFRelease(url);
	if (!src)
		return false;

	/* Downsample oversized photos/album covers (e.g. 5400x5400 / 6000x6000)
	   via ImageIO thumbnailing and honor EXIF orientation automatically. */
	const int k_max_dim = EGFX_IMAGE_MAX_DIM;
	CGImageRef img = NULL;
	CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
	int src_w = 0, src_h = 0, orient = 1;
	if (props) {
		CFNumberRef nw = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
		CFNumberRef nh = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
		CFNumberRef no = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
		if (nw) CFNumberGetValue(nw, kCFNumberIntType, &src_w);
		if (nh) CFNumberGetValue(nh, kCFNumberIntType, &src_h);
		if (no) CFNumberGetValue(no, kCFNumberIntType, &orient);
		CFRelease(props);
	}
	if (src_w > k_max_dim || src_h > k_max_dim || orient > 1) {
		int max_px = (src_w > k_max_dim || src_h > k_max_dim)
			? k_max_dim : (src_w > src_h ? src_w : src_h);
		if (max_px < 1) max_px = k_max_dim;
		CFNumberRef max_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &max_px);
		if (max_num) {
			const void *tkeys[] = {
				kCGImageSourceCreateThumbnailFromImageAlways,
				kCGImageSourceThumbnailMaxPixelSize,
				kCGImageSourceCreateThumbnailWithTransform
			};
			const void *tvals[] = {
				kCFBooleanTrue,
				max_num,
				kCFBooleanTrue
			};
			CFDictionaryRef topts = CFDictionaryCreate(
				kCFAllocatorDefault, tkeys, tvals, 3,
				&kCFTypeDictionaryKeyCallBacks,
				&kCFTypeDictionaryValueCallBacks);
			if (topts) {
				img = CGImageSourceCreateThumbnailAtIndex(src, 0, topts);
				CFRelease(topts);
			}
			CFRelease(max_num);
		}
	}
	if (!img)
		img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
	CFRelease(src);
	if (!img)
		return false;

	size_t w = CGImageGetWidth(img);
	size_t h = CGImageGetHeight(img);
	if (w == 0 || h == 0 || w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT) {
		CGImageRelease(img);
		return false;
	}

	uint8_t *buf = calloc(w * h * 4u, 1);
	if (!buf) {
		CGImageRelease(img);
		return false;
	}
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	if (!cs)
		cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(
		buf, w, h, 8, w * 4u, cs,
		kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	CGColorSpaceRelease(cs);
	if (!cg) {
		free(buf);
		CGImageRelease(img);
		return false;
	}
	CGContextDrawImage(cg, CGRectMake(0, 0, (CGFloat) w, (CGFloat) h), img);
	CGContextRelease(cg);
	CGImageRelease(img);

	/* CoreGraphics wrote premultiplied RGBA8 directly; zero CPU pass needed. */
	*out_rgba = buf;
	*out_w = (int) w;
	*out_h = (int) h;
	return true;
}
