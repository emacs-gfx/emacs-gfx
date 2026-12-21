#!/usr/bin/env python3
"""Single-source 2D shader generator & Vulkan 1.0 SPIR-V compiler for egfx.

Generates mathematically identical shader pipelines across all 3 native GPU
backends from one canonical specification:
  - Vulkan 1.0 GLSL 450 (`native/shaders/*.{vert,frag}`) + SPIR-V (`providers/egfx_vk_spv.h`)
  - macOS Metal MSL     (`providers/egfx_shaders_msl.h`)
  - Windows D3D11 HLSL  (`providers/egfx_shaders_hlsl.h`)

Key rendering contract:
  - Unstroked sharp rectangles (`kind == 1` with `!(stroke.a > 0 && lw > 0)`)
    are clipped and snapped deterministically to integer device-pixel edges in
    the vertex stage and emitted with zero SDF feathering (`aa = 0`) in the
    fragment stage, guaranteeing 100% watertight, zero-seam adjacent tiles at
    any fractional DPI or UI scale.
  - Rounded rects (`kind == 2`), stroked shapes, circles, lines, curves,
    triangle diagonals (`kind == 6`), arcs (`kind == 7`), and drop shadows
    (`kind == 9`) retain analytical SDF anti-aliasing.

Usage:
  python3 compile-spv.py            # write GLSL/MSL/HLSL + compile SPIR-V via glslc
  python3 compile-spv.py --no-spv   # write GLSL/MSL/HLSL headers only
  python3 compile-spv.py --check    # verify GLSL/MSL/HLSL headers have zero drift
"""

from __future__ import annotations

import argparse
import os
import shutil
import struct
import subprocess
import sys
import tempfile

SHADERS = [
    ("px_vert",  "px.vert"),
    ("px_frag",  "px.frag"),
    ("d2_vert",  "d2.vert"),
    ("d2_frag",  "d2.frag"),
    ("img_vert", "img.vert"),
    ("img_frag", "img.frag"),
    ("lbl_vert", "lbl.vert"),
    ("lbl_frag", "lbl.frag"),
]


def _sdf_helpers(lang: str) -> str:
    """Return shared analytical 2D SDF distance functions for LANG."""
    if lang == "glsl":
        f2 = "vec2"
        f4 = "vec4"
        z2 = "0.0"
        r2 = "r"
        lit = lambda s: s
        inl = ""
        unroll = ""
    elif lang == "msl":
        f2 = "float2"
        f4 = "float4"
        z2 = "0.0f"
        r2 = "r"
        lit = lambda s: f"{s}f"
        inl = "static inline "
        unroll = ""
    else:  # hlsl
        f2 = "float2"
        f4 = "float4"
        z2 = "float2(0.0f, 0.0f)"
        r2 = "float2(r, r)"
        lit = lambda s: f"{s}f"
        inl = ""
        unroll = "  [unroll]\n"

    return (
        f"{inl}float sdRoundBox({f2} p, {f2} b, float r) {{\n"
        f"  {f2} q = abs(p) - b + {r2};\n"
        f"  return min(max(q.x, q.y), {lit('0.0')}) + length(max(q, {z2})) - r;\n"
        f"}}\n\n"
        f"{inl}float sdRoundBox4({f2} p, {f2} b, {f4} r4) {{\n"
        f"  float r = (p.x > {lit('0.0')}) ? ((p.y > {lit('0.0')}) ? r4.z : r4.y)\n"
        f"                         : ((p.y > {lit('0.0')}) ? r4.w : r4.x);\n"
        f"  r = min(max(r, {lit('0.0')}), min(b.x, b.y));\n"
        f"  {f2} q = abs(p) - b + {r2};\n"
        f"  return min(max(q.x, q.y), {lit('0.0')}) + length(max(q, {z2})) - r;\n"
        f"}}\n\n"
        f"{inl}float sdSegment({f2} p, {f2} a, {f2} b) {{\n"
        f"  {f2} pa = p - a, ba = b - a;\n"
        f"  float h = clamp(dot(pa, ba) / max(dot(ba, ba), {lit('1e-6')}), {lit('0.0')}, {lit('1.0')});\n"
        f"  return length(pa - ba * h);\n"
        f"}}\n\n"
        f"{inl}float sdCubicApprox({f2} p, {f2} p0, {f2} p1, {f2} p2, {f2} p3) {{\n"
        f"  const float h  = {lit('0.0625')};\n"
        f"  const float h2 = {lit('0.00390625')};\n"
        f"  const float h3 = {lit('0.000244140625')};\n"
        f"  {f2} a = -p0 + {lit('3.0')} * (p1 - p2) + p3;\n"
        f"  {f2} b = {lit('3.0')} * (p0 - {lit('2.0')} * p1 + p2);\n"
        f"  {f2} c = {lit('3.0')} * (p1 - p0);\n"
        f"  {f2} d1 = a * h3 + b * h2 + c * h;\n"
        f"  {f2} d2 = {lit('6.0')} * a * h3 + {lit('2.0')} * b * h2;\n"
        f"  {f2} d3 = {lit('6.0')} * a * h3;\n"
        f"  float d = {lit('1e9')};\n"
        f"  {f2} prev = p0;\n"
        f"  {f2} cur = p0;\n"
        f"{unroll}"
        f"  for (int k = 0; k < 16; k++) {{\n"
        f"    cur += d1;\n"
        f"    d1 += d2;\n"
        f"    d2 += d3;\n"
        f"    d = min(d, sdSegment(p, prev, cur));\n"
        f"    prev = cur;\n"
        f"  }}\n"
        f"  return d;\n"
        f"}}\n\n"
        f"{inl}float sdTriangle({f2} p, {f2} p0, {f2} p1, {f2} p2) {{\n"
        f"  {f2} e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;\n"
        f"  {f2} v0 = p - p0, v1 = p - p1, v2 = p - p2;\n"
        f"  {f2} pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), {lit('1e-6')}), {lit('0.0')}, {lit('1.0')});\n"
        f"  {f2} pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), {lit('1e-6')}), {lit('0.0')}, {lit('1.0')});\n"
        f"  {f2} pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), {lit('1e-6')}), {lit('0.0')}, {lit('1.0')});\n"
        f"  float s = sign(e0.x * e2.y - e0.y * e2.x);\n"
        f"  {f2} d = min(min({f2}(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),\n"
        f"                   {f2}(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),\n"
        f"                   {f2}(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));\n"
        f"  return -sqrt(d.x) * sign(d.y);\n"
        f"}}\n\n"
        f"{inl}float sdArcWedge({f2} p, float r_out, float r_in, float sweep, {f4} arc_trig) {{\n"
        f"  float sw = clamp(sweep, {lit('0.0')}, {lit('6.2831853')});\n"
        f"  float len_p = length(p);\n"
        f"  float d_rad = (r_in > {lit('0.0')}) ? max(len_p - r_out, r_in - len_p) : (len_p - r_out);\n"
        f"  if (sw >= {lit('6.282')}) return d_rad;\n"
        f"  {f2} q = {f2}(arc_trig.x * p.x - arc_trig.y * p.y,\n"
        f"                abs(arc_trig.y * p.x + arc_trig.x * p.y));\n"
        f"  {f2} dir = arc_trig.zw;\n"
        f"  float m = length(q - dir * clamp(dot(q, dir), max(r_in, {lit('0.0')}), r_out));\n"
        f"  float side = sign(dir.x * q.y - dir.y * q.x);\n"
        f"  return max(d_rad, m * side);\n"
        f"}}\n"
    )


def build_glsl_sources() -> dict[str, str]:
    """Generate all 8 Vulkan GLSL 450 shader files."""
    out: dict[str, str] = {}

    out["px.vert"] = """#version 450

layout(location = 0) out vec2 v_uv;

void main() {
    vec2 p = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : -1.0,
                  (gl_VertexIndex & 2) != 0 ? 1.0 : -1.0);
    gl_Position = vec4(p, 0.0, 1.0);
    v_uv = p * 0.5 + 0.5;
}
"""

    out["px.frag"] = """#version 450

layout(location = 0) in vec2 v_uv;
layout(set = 0, binding = 0) uniform sampler2D u_tex;
layout(location = 0) out vec4 o_col;

void main() {
    vec4 c = texture(u_tex, v_uv);
    o_col = vec4(c.rgb * c.a, c.a);
}
"""

    out["d2.vert"] = """#version 450

layout(push_constant) uniform D2Push {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(std430, set = 0, binding = 0) readonly buffer CmdBuf {
    vec4 cmds[];
};

layout(std430, set = 0, binding = 1) readonly buffer GrpBuf {
    vec4 groups[];
};

layout(location = 0)  flat out vec4 v_c0;
layout(location = 1)  flat out vec4 v_c1;
layout(location = 2)  flat out vec4 v_c2;
layout(location = 3)  flat out vec4 v_fill;
layout(location = 4)  flat out vec4 v_stroke;
layout(location = 5)  flat out vec4 v_clip;
layout(location = 6)  flat out vec4 v_gxf;
layout(location = 7)  flat out vec4 v_gclip;
layout(location = 8)  flat out vec4 v_gp;
layout(location = 9)  flat out vec4 v_gc;
layout(location = 10) flat out vec4 v_arc;
layout(location = 11)      out vec4 v_pos;

void main() {
    int idx = u.base_idx + gl_InstanceIndex;
    uint base = uint(idx) * 9u;
    vec4 c0     = cmds[base + 0u];
    vec4 c1     = cmds[base + 1u];
    vec4 c2     = cmds[base + 2u];
    vec4 fill   = cmds[base + 3u];
    vec4 stroke = cmds[base + 4u];
    vec4 clip   = cmds[base + 5u];
    vec4 c8     = cmds[base + 8u];
    uint gslot  = uint(max(int(c8.x + 0.5), 0));
    vec4 gxf    = groups[gslot * 2u + 0u];
    vec4 gclip  = groups[gslot * 2u + 1u];

    v_c0     = c0;
    v_c1     = c1;
    v_c2     = c2;
    v_fill   = fill;
    v_stroke = stroke;
    v_clip   = clip;
    v_gxf    = gxf;
    v_gclip  = gclip;
    v_gp     = vec4(0.0);
    v_gc     = vec4(0.0);
    v_arc    = vec4(0.0);

    if (gxf.w <= 0.001) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        v_pos = vec4(0.0);
        return;
    }

    float sc = max(u.scale, 0.001);
    float gsc = max(gxf.z, 0.001);
    int kind = int(c0.x + 0.5);
    bool crisp_rect = (kind == 1) && !(stroke.a > 0.0 && c2.z > 0.0);
    float pad = crisp_rect ? 0.0 : (max(c2.z * 0.5, 0.0) + 3.0 / gsc);
    vec2 log_res = u.res / sc;
    vec2 bmin = vec2(0.0);
    vec2 bmax = log_res;

    if (kind == 1 || kind == 2) {
        bmin = vec2(c0.y, c0.z) - pad;
        bmax = vec2(c0.y + c0.w, c0.z + c1.x) + pad;
    } else if (kind == 9) {
        float margin = max(c1.y, 0.5 / gsc) * 2.5 + max(c1.z, 0.0) + 3.0 / gsc;
        bmin = vec2(c0.y, c0.z) - margin;
        bmax = vec2(c0.y + c0.w, c0.z + c1.x) + margin;
    } else if (kind == 3 || kind == 7) {
        float r = c0.w + pad;
        bmin = vec2(c0.y - r, c0.z - r);
        bmax = vec2(c0.y + r, c0.z + r);
    } else if (kind == 4) {
        bmin = min(vec2(c0.y, c0.z), vec2(c0.w, c1.x)) - pad;
        bmax = max(vec2(c0.y, c0.z), vec2(c0.w, c1.x)) + pad;
    } else if (kind == 5) {
        vec2 p0 = vec2(c0.y, c0.z), p1 = vec2(c0.w, c1.x);
        vec2 p2 = vec2(c1.y, c1.z), p3 = vec2(c1.w, c2.x);
        bmin = min(min(p0, p1), min(p2, p3)) - pad;
        bmax = max(max(p0, p1), max(p2, p3)) + pad;
    } else if (kind == 6) {
        vec2 a = vec2(c0.y, c0.z), b = vec2(c0.w, c1.x), c = vec2(c1.y, c1.z);
        bmin = min(a, min(b, c)) - pad;
        bmax = max(a, max(b, c)) + pad;
    }

    if (clip.z > 0.0 && clip.w > 0.0) {
        bmin = max(bmin, clip.xy);
        bmax = min(bmax, clip.xy + clip.zw);
        if (bmax.x <= bmin.x || bmax.y <= bmin.y) {
            gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
            v_pos = vec4(0.0);
            return;
        }
    }

    vec2 wmin = bmin * gxf.z + gxf.xy;
    vec2 wmax = bmax * gxf.z + gxf.xy;
    vec2 cmin = vec2(0.0);
    vec2 cmax = log_res;
    if (gclip.z > 0.0 && gclip.w > 0.0) {
        cmin = max(cmin, gclip.xy);
        cmax = min(cmax, gclip.xy + gclip.zw);
    }
    wmin = max(wmin, cmin);
    wmax = min(wmax, cmax);
    if (wmax.x <= wmin.x || wmax.y <= wmin.y) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        v_pos = vec4(0.0);
        return;
    }

    if (crisp_rect) {
        vec2 pmin = floor(wmin * sc + 0.5);
        vec2 pmax = floor(wmax * sc + 0.5);
        if (pmax.x <= pmin.x && c0.w * gsc * sc < 1.0) pmax.x = pmin.x + 1.0;
        if (pmax.y <= pmin.y && c1.x * gsc * sc < 1.0) pmax.y = pmin.y + 1.0;
        if (pmax.x <= pmin.x || pmax.y <= pmin.y) {
            gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
            v_pos = vec4(0.0);
            return;
        }
        wmin = pmin / sc;
        wmax = pmax / sc;
    }

    int grad_mode = int(c2.w + 0.5);
    if (grad_mode != 0) {
        vec4 gp = cmds[base + 6u];
        v_gc = cmds[base + 7u];
        if (grad_mode == 1) {
            vec2 d0 = gp.zw - gp.xy;
            float inv = 1.0 / max(dot(d0, d0), 1e-6);
            v_gp = vec4(gp.xy, d0 * inv);
        } else {
            v_gp = vec4(gp.xy, 1.0 / max(gp.z, 1e-6), 0.0);
        }
    }
    if (kind == 7) {
        float sw = clamp(c1.z, 0.0, 6.2831853);
        float half_sw = sw * 0.5;
        float mid = c1.y + half_sw;
        v_arc = vec4(cos(-mid), sin(-mid), cos(half_sw), sin(half_sw));
    }

    vec2 corner = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                       (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    vec2 wp = mix(wmin, wmax, corner);
    vec2 lp = (wp - gxf.xy) / gsc;
    v_pos = vec4(lp, wp);
    vec2 ndc = (wp * sc / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
"""

    out["d2.frag"] = (
        """#version 450

layout(push_constant) uniform D2Push {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(location = 0)  flat in vec4 v_c0;
layout(location = 1)  flat in vec4 v_c1;
layout(location = 2)  flat in vec4 v_c2;
layout(location = 3)  flat in vec4 v_fill;
layout(location = 4)  flat in vec4 v_stroke;
layout(location = 5)  flat in vec4 v_clip;
layout(location = 6)  flat in vec4 v_gxf;
layout(location = 7)  flat in vec4 v_gclip;
layout(location = 8)  flat in vec4 v_gp;
layout(location = 9)  flat in vec4 v_gc;
layout(location = 10) flat in vec4 v_arc;
layout(location = 11)      in vec4 v_pos;

layout(location = 0) out vec4 o_col;

"""
        + _sdf_helpers("glsl")
        + """
void main() {
    vec2 v_px = v_pos.xy;
    vec2 v_wpx = v_pos.zw;
    vec4 c0 = v_c0;
    vec4 c1 = v_c1;
    vec4 c2 = v_c2;
    vec4 fill = v_fill;
    vec4 stroke = v_stroke;
    float gsc = max(v_gxf.z, 0.001);
    float gop = v_gxf.w;
    int kind = int(c0.x + 0.5);
    bool crisp_rect = (kind == 1) && !(stroke.a > 0.0 && c2.z > 0.0);

    if (!crisp_rect) {
        if (v_gclip.z > 0.0 && v_gclip.w > 0.0) {
            if (v_wpx.x < v_gclip.x || v_wpx.y < v_gclip.y
                || v_wpx.x > v_gclip.x + v_gclip.z || v_wpx.y > v_gclip.y + v_gclip.w)
                discard;
        }
        vec4 clip = v_clip;
        if (clip.z > 0.0 && clip.w > 0.0) {
            if (v_px.x < clip.x || v_px.y < clip.y
                || v_px.x > clip.x + clip.z || v_px.y > clip.y + clip.w)
                discard;
        }
    }

    if (kind == 9) {
        float blur = max(c1.y, 0.5 / gsc);
        float spread = c1.z;
        vec2 half_sz = max(vec2(c0.w, c1.x) * 0.5 + vec2(spread), vec2(0.5 / gsc));
        vec2 center = vec2(c0.y, c0.z) + vec2(c0.w, c1.x) * 0.5;
        float r = min(max(c2.y + spread, 0.0), min(half_sz.x, half_sz.y));
        float d = sdRoundBox(v_px - center, half_sz, r);
        float sigma = max(blur * 0.55, 0.5 / gsc);
        float e = exp(-1.6 * clamp(d / sigma, -10.0, 10.0));
        float a = fill.a * gop * (e / (1.0 + e));
        if (a <= 0.002) discard;
        o_col = vec4(fill.rgb * a, a);
        return;
    }

    int grad_mode = int(c2.w + 0.5);
    if (grad_mode == 1) {
        float t = clamp(dot(v_px - v_gp.xy, v_gp.zw), 0.0, 1.0);
        fill = mix(fill, v_gc, t);
    } else if (grad_mode == 2) {
        float t = clamp(length(v_px - v_gp.xy) * v_gp.z, 0.0, 1.0);
        fill = mix(fill, v_gc, t);
    }

    fill.a *= gop;
    stroke.a *= gop;

    if (crisp_rect) {
        if (fill.a <= 0.001) discard;
        o_col = vec4(fill.rgb * fill.a, fill.a);
        return;
    }

    float aa = (0.75 / max(u.scale, 1.0)) / gsc;
    float lw = c2.z;
    float d = 1e6;
    bool stroked_only = false;

    if (kind == 1 || kind == 2) {
        vec2 half_sz = vec2(c0.w, c1.x) * 0.5;
        vec2 center = vec2(c0.y, c0.z) + half_sz;
        if (kind == 2 && c2.y < 0.0) {
            d = sdRoundBox4(v_px - center, half_sz, vec4(c1.y, c1.z, c1.w, c2.x));
        } else {
            float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0;
            d = sdRoundBox(v_px - center, half_sz, r);
        }
    } else if (kind == 3) {
        d = length(v_px - vec2(c0.y, c0.z)) - c0.w;
    } else if (kind == 4) {
        d = sdSegment(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x)) - max(lw * 0.5, 0.5 / gsc);
        stroked_only = true;
    } else if (kind == 5) {
        d = sdCubicApprox(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x),
                          vec2(c1.y, c1.z), vec2(c1.w, c2.x)) - max(lw * 0.5, 0.5 / gsc);
        stroked_only = true;
    } else if (kind == 6) {
        d = sdTriangle(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x), vec2(c1.y, c1.z));
    } else if (kind == 7) {
        d = sdArcWedge(v_px - vec2(c0.y, c0.z), c0.w, c1.x, c1.z, v_arc);
    }

    vec4 col = vec4(0.0);
    if (stroked_only) {
        float a = 1.0 - smoothstep(-aa, aa, d);
        col = vec4(stroke.rgb, stroke.a * a);
    } else {
        float edge_lo = (kind == 6) ? 0.0 : -aa;
        float fill_a = (fill.a > 0.0) ? (1.0 - smoothstep(edge_lo, aa, d)) * fill.a : 0.0;
        col = vec4(fill.rgb, fill_a);
        if (stroke.a > 0.0 && lw > 0.0) {
            float sd = abs(d) - lw * 0.5;
            float sa = (1.0 - smoothstep(-aa, aa, sd)) * stroke.a;
            col.rgb = mix(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0 - sa), 1e-5));
            col.a = sa + col.a * (1.0 - sa);
        }
    }
    if (col.a <= 0.001) discard;
    o_col = vec4(col.rgb * col.a, col.a);
}
"""
    )

    out["img.vert"] = """#version 450

layout(push_constant) uniform ImgPush {
    vec4  rect;
    vec4  clip;
    vec2  res;
    float scale;
    float radius;
    float opacity;
    float angle;
} u;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec2 v_px;
layout(location = 2) out vec2 v_local;

void main() {
    vec2 c = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                  (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    v_uv = c;
    vec2 half_sz = u.rect.zw * 0.5;
    vec2 center = u.rect.xy + half_sz;
    vec2 local_off = (c - 0.5) * u.rect.zw;
    vec2 rot_off = local_off;
    if (abs(u.angle) > 1e-5) {
        float ca = cos(u.angle);
        float sa = sin(u.angle);
        rot_off = vec2(local_off.x * ca - local_off.y * sa,
                       local_off.x * sa + local_off.y * ca);
    }
    vec2 lp = center + rot_off;
    v_px = lp;
    v_local = local_off;
    vec2 ndc = (lp * u.scale / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
"""

    out["img.frag"] = """#version 450

layout(push_constant) uniform ImgPush {
    vec4  rect;
    vec4  clip;
    vec2  res;
    float scale;
    float radius;
    float opacity;
    float angle;
} u;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec2 v_px;
layout(location = 2) in vec2 v_local;
layout(location = 0) out vec4 o_col;

float sdRoundBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
    if (u.clip.z > 0.0 && u.clip.w > 0.0) {
        if (v_px.x < u.clip.x || v_px.y < u.clip.y
            || v_px.x > u.clip.x + u.clip.z || v_px.y > u.clip.y + u.clip.w)
            discard;
    }
    /* Texture is stored premultiplied RGBA8 for fringe-free bilinear filtering. */
    vec4 texel = texture(u_tex, v_uv);
    float mask = u.opacity;
    if (u.radius > 0.0) {
        vec2 half_sz = u.rect.zw * 0.5;
        float r = min(u.radius, min(half_sz.x, half_sz.y));
        float d = sdRoundBox(v_local, half_sz, r);
        float aa = 0.75 / max(u.scale, 1.0);
        mask *= 1.0 - smoothstep(-aa, aa, d);
    }
    vec4 out_c = texel * mask;
    if (out_c.a <= 0.004) discard;
    o_col = out_c;
}
"""

    out["lbl.vert"] = """#version 450

layout(push_constant) uniform LblPush {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(std430, set = 0, binding = 0) readonly buffer LblBuf {
    vec4 lcmds[];
};

layout(location = 0)      out vec2  v_uv;
layout(location = 1)      out vec2  v_px;
layout(location = 2) flat out vec4  v_col;
layout(location = 3) flat out vec4  v_clip;
layout(location = 4) flat out float v_is_color;

void main() {
    uint base = uint(u.base_idx + gl_InstanceIndex) * 4u;
    vec4 rect = lcmds[base + 0u];
    vec4 uvr  = lcmds[base + 1u];
    v_col      = lcmds[base + 2u];
    v_clip     = lcmds[base + 3u];
    v_is_color = (uvr.z < 0.0) ? 1.0 : 0.0;
    float du   = abs(uvr.z);
    vec2 c = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                  (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    v_uv = uvr.xy + c * vec2(du, uvr.w);
    vec2 lp = rect.xy + c * rect.zw;
    v_px = lp;
    vec2 ndc = (lp * u.scale / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
"""

    out["lbl.frag"] = """#version 450

layout(set = 0, binding = 1) uniform sampler2D u_tex;

layout(location = 0)      in vec2  v_uv;
layout(location = 1)      in vec2  v_px;
layout(location = 2) flat in vec4  v_col;
layout(location = 3) flat in vec4  v_clip;
layout(location = 4) flat in float v_is_color;
layout(location = 0) out vec4 o_col;

void main() {
    if (v_clip.z > 0.0 && v_clip.w > 0.0) {
        if (v_px.x < v_clip.x || v_px.y < v_clip.y
            || v_px.x > v_clip.x + v_clip.z || v_px.y > v_clip.y + v_clip.w)
            discard;
    }
    /* Atlas stores premultiplied RGBA8 (color emoji or white alpha mask). */
    vec4 t = texture(u_tex, v_uv);
    float a = t.a * v_col.a;
    if (a <= 0.004) discard;
    o_col = (v_is_color > 0.5) ? (t * v_col.a) : vec4(v_col.rgb * a, a);
}
"""
    return out


def _c_string_literal(src: str, *, objc_nsstring: bool = False) -> str:
    lines = src.rstrip("\n").split("\n")
    prefix = "@" if objc_nsstring else ""
    body = "\n".join(f'"{line}\\n"' for line in lines)
    return f"{prefix}\n{body};"


def build_msl_header() -> str:
    """Generate `providers/egfx_shaders_msl.h` for macOS Metal."""
    msl = (
        """#include <metal_stdlib>
using namespace metal;

struct PxOut {
  float4 pos [[position]];
  float2 uv;
};

vertex PxOut px_vs(uint vid [[vertex_id]]) {
  float2 p = float2((vid & 1u) ? 1.0f : -1.0f,
                    (vid & 2u) ? 1.0f : -1.0f);
  PxOut o;
  o.pos = float4(p, 0.0f, 1.0f);
  o.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);
  return o;
}

fragment float4 px_fs(PxOut in [[stage_in]],
                      texture2d<float> u_tex [[texture(0)]],
                      sampler u_samp [[sampler(0)]]) {
  float4 c = u_tex.sample(u_samp, in.uv);
  return float4(c.rgb * c.a, c.a);
}

struct D2Uniforms {
  float2 res;
  float  scale;
  int    base_idx;
};

struct D2Out {
  float4 pos      [[position]];
  float4 v_c0     [[flat]];
  float4 v_c1     [[flat]];
  float4 v_c2     [[flat]];
  float4 v_fill   [[flat]];
  float4 v_stroke [[flat]];
  float4 v_clip   [[flat]];
  float4 v_gxf    [[flat]];
  float4 v_gclip  [[flat]];
  float4 v_gp     [[flat]];
  float4 v_gc     [[flat]];
  float4 v_arc    [[flat]];
  float4 v_pos;
};

vertex D2Out d2_vs(uint vid [[vertex_id]],
                   uint iid [[instance_id]],
                   constant D2Uniforms &u [[buffer(0)]],
                   device const float4 *cmds [[buffer(1)]],
                   device const float4 *groups [[buffer(2)]]) {
  D2Out o;
  int idx = u.base_idx + int(iid);
  uint base = uint(idx) * 9u;
  float4 c0 = cmds[base + 0u];
  float4 c1 = cmds[base + 1u];
  float4 c2 = cmds[base + 2u];
  float4 fill = cmds[base + 3u];
  float4 stroke = cmds[base + 4u];
  float4 clip = cmds[base + 5u];
  float4 c8 = cmds[base + 8u];
  uint gslot = uint(max(int(c8.x + 0.5f), 0));
  float4 gxf = groups[gslot * 2u + 0u];
  float4 gclip = groups[gslot * 2u + 1u];
  o.v_c0 = c0;
  o.v_c1 = c1;
  o.v_c2 = c2;
  o.v_fill = fill;
  o.v_stroke = stroke;
  o.v_clip = clip;
  o.v_gxf = gxf;
  o.v_gclip = gclip;
  o.v_gp = float4(0.0f);
  o.v_gc = float4(0.0f);
  o.v_arc = float4(0.0f);
  if (gxf.w <= 0.001f) {
    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
    o.v_pos = float4(0.0f);
    return o;
  }
  float sc = max(u.scale, 0.001f);
  float gsc = max(gxf.z, 0.001f);
  int kind = int(c0.x + 0.5f);
  bool crisp_rect = (kind == 1) && !(stroke.a > 0.0f && c2.z > 0.0f);
  float pad = crisp_rect ? 0.0f : (max(c2.z * 0.5f, 0.0f) + 3.0f / gsc);
  float2 log_res = u.res / sc;
  float2 bmin = float2(0.0f);
  float2 bmax = log_res;
  if (kind == 1 || kind == 2) {
    bmin = float2(c0.y, c0.z) - pad;
    bmax = float2(c0.y + c0.w, c0.z + c1.x) + pad;
  } else if (kind == 9) {
    float margin = max(c1.y, 0.5f / gsc) * 2.5f + max(c1.z, 0.0f) + 3.0f / gsc;
    bmin = float2(c0.y, c0.z) - margin;
    bmax = float2(c0.y + c0.w, c0.z + c1.x) + margin;
  } else if (kind == 3 || kind == 7) {
    float r = c0.w + pad;
    bmin = float2(c0.y - r, c0.z - r);
    bmax = float2(c0.y + r, c0.z + r);
  } else if (kind == 4) {
    bmin = min(float2(c0.y, c0.z), float2(c0.w, c1.x)) - pad;
    bmax = max(float2(c0.y, c0.z), float2(c0.w, c1.x)) + pad;
  } else if (kind == 5) {
    float2 p0 = float2(c0.y, c0.z), p1 = float2(c0.w, c1.x);
    float2 p2 = float2(c1.y, c1.z), p3 = float2(c1.w, c2.x);
    bmin = min(min(p0, p1), min(p2, p3)) - pad;
    bmax = max(max(p0, p1), max(p2, p3)) + pad;
  } else if (kind == 6) {
    float2 a = float2(c0.y, c0.z), b = float2(c0.w, c1.x), c = float2(c1.y, c1.z);
    bmin = min(a, min(b, c)) - pad;
    bmax = max(a, max(b, c)) + pad;
  }
  if (clip.z > 0.0f && clip.w > 0.0f) {
    bmin = max(bmin, clip.xy);
    bmax = min(bmax, clip.xy + clip.zw);
    if (bmax.x <= bmin.x || bmax.y <= bmin.y) {
      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
      o.v_pos = float4(0.0f);
      return o;
    }
  }
  float2 wmin = bmin * gxf.z + gxf.xy;
  float2 wmax = bmax * gxf.z + gxf.xy;
  float2 cmin = float2(0.0f);
  float2 cmax = log_res;
  if (gclip.z > 0.0f && gclip.w > 0.0f) {
    cmin = max(cmin, gclip.xy);
    cmax = min(cmax, gclip.xy + gclip.zw);
  }
  wmin = max(wmin, cmin);
  wmax = min(wmax, cmax);
  if (wmax.x <= wmin.x || wmax.y <= wmin.y) {
    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
    o.v_pos = float4(0.0f);
    return o;
  }
  if (crisp_rect) {
    float2 pmin = floor(wmin * sc + 0.5f);
    float2 pmax = floor(wmax * sc + 0.5f);
    if (pmax.x <= pmin.x && c0.w * gsc * sc < 1.0f) pmax.x = pmin.x + 1.0f;
    if (pmax.y <= pmin.y && c1.x * gsc * sc < 1.0f) pmax.y = pmin.y + 1.0f;
    if (pmax.x <= pmin.x || pmax.y <= pmin.y) {
      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
      o.v_pos = float4(0.0f);
      return o;
    }
    wmin = pmin / sc;
    wmax = pmax / sc;
  }
  int grad_mode = int(c2.w + 0.5f);
  if (grad_mode != 0) {
    float4 gp = cmds[base + 6u];
    o.v_gc = cmds[base + 7u];
    if (grad_mode == 1) {
      float2 d0 = gp.zw - gp.xy;
      float inv = 1.0f / max(dot(d0, d0), 1e-6f);
      o.v_gp = float4(gp.xy, d0 * inv);
    } else {
      o.v_gp = float4(gp.xy, 1.0f / max(gp.z, 1e-6f), 0.0f);
    }
  }
  if (kind == 7) {
    float sw = clamp(c1.z, 0.0f, 6.2831853f);
    float half_sw = sw * 0.5f;
    float mid = c1.y + half_sw;
    o.v_arc = float4(cos(-mid), sin(-mid), cos(half_sw), sin(half_sw));
  }
  float2 corner = float2((vid & 1u) ? 1.0f : 0.0f,
                         (vid & 2u) ? 1.0f : 0.0f);
  float2 wp = mix(wmin, wmax, corner);
  float2 lp = (wp - gxf.xy) / gsc;
  o.v_pos = float4(lp, wp);
  float2 ndc = (wp * sc / max(u.res, float2(1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

"""
        + _sdf_helpers("msl")
        + """
fragment float4 d2_fs(D2Out in [[stage_in]],
                      constant D2Uniforms &u [[buffer(0)]]) {
  float2 v_px = in.v_pos.xy;
  float2 v_wpx = in.v_pos.zw;
  float4 c0 = in.v_c0;
  float4 c1 = in.v_c1;
  float4 c2 = in.v_c2;
  float4 fill = in.v_fill;
  float4 stroke = in.v_stroke;
  float gsc = max(in.v_gxf.z, 0.001f);
  float gop = in.v_gxf.w;
  int kind = int(c0.x + 0.5f);
  bool crisp_rect = (kind == 1) && !(stroke.a > 0.0f && c2.z > 0.0f);
  if (!crisp_rect) {
    if (in.v_gclip.z > 0.0f && in.v_gclip.w > 0.0f) {
      if (v_wpx.x < in.v_gclip.x || v_wpx.y < in.v_gclip.y
          || v_wpx.x > in.v_gclip.x + in.v_gclip.z || v_wpx.y > in.v_gclip.y + in.v_gclip.w)
        discard_fragment();
    }
    float4 clip = in.v_clip;
    if (clip.z > 0.0f && clip.w > 0.0f) {
      if (v_px.x < clip.x || v_px.y < clip.y
          || v_px.x > clip.x + clip.z || v_px.y > clip.y + clip.w)
        discard_fragment();
    }
  }
  if (kind == 9) {
    float blur = max(c1.y, 0.5f / gsc);
    float spread = c1.z;
    float2 half_sz = max(float2(c0.w, c1.x) * 0.5f + float2(spread), float2(0.5f / gsc));
    float2 center = float2(c0.y, c0.z) + float2(c0.w, c1.x) * 0.5f;
    float r = min(max(c2.y + spread, 0.0f), min(half_sz.x, half_sz.y));
    float d = sdRoundBox(v_px - center, half_sz, r);
    float sigma = max(blur * 0.55f, 0.5f / gsc);
    float e = exp(-1.6f * clamp(d / sigma, -10.0f, 10.0f));
    float a = fill.a * gop * (e / (1.0f + e));
    if (a <= 0.002f) discard_fragment();
    return float4(fill.rgb * a, a);
  }
  int grad_mode = int(c2.w + 0.5f);
  if (grad_mode == 1) {
    float t = clamp(dot(v_px - in.v_gp.xy, in.v_gp.zw), 0.0f, 1.0f);
    fill = mix(fill, in.v_gc, t);
  } else if (grad_mode == 2) {
    float t = clamp(length(v_px - in.v_gp.xy) * in.v_gp.z, 0.0f, 1.0f);
    fill = mix(fill, in.v_gc, t);
  }
  fill.a *= gop;
  stroke.a *= gop;
  if (crisp_rect) {
    if (fill.a <= 0.001f) discard_fragment();
    return float4(fill.rgb * fill.a, fill.a);
  }
  float aa = (0.75f / max(u.scale, 1.0f)) / gsc;
  float lw = c2.z;
  float d = 1e6f;
  bool stroked_only = false;
  if (kind == 1 || kind == 2) {
    float2 half_sz = float2(c0.w, c1.x) * 0.5f;
    float2 center = float2(c0.y, c0.z) + half_sz;
    if (kind == 2 && c2.y < 0.0f) {
      d = sdRoundBox4(v_px - center, half_sz, float4(c1.y, c1.z, c1.w, c2.x));
    } else {
      float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0f;
      d = sdRoundBox(v_px - center, half_sz, r);
    }
  } else if (kind == 3) {
    d = length(v_px - float2(c0.y, c0.z)) - c0.w;
  } else if (kind == 4) {
    d = sdSegment(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x)) - max(lw * 0.5f, 0.5f / gsc);
    stroked_only = true;
  } else if (kind == 5) {
    d = sdCubicApprox(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x),
                      float2(c1.y, c1.z), float2(c1.w, c2.x)) - max(lw * 0.5f, 0.5f / gsc);
    stroked_only = true;
  } else if (kind == 6) {
    d = sdTriangle(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x), float2(c1.y, c1.z));
  } else if (kind == 7) {
    d = sdArcWedge(v_px - float2(c0.y, c0.z), c0.w, c1.x, c1.z, in.v_arc);
  }
  float4 col = float4(0.0f);
  if (stroked_only) {
    float a = 1.0f - smoothstep(-aa, aa, d);
    col = float4(stroke.rgb, stroke.a * a);
  } else {
    float edge_lo = (kind == 6) ? 0.0f : -aa;
    float fill_a = (fill.a > 0.0f) ? (1.0f - smoothstep(edge_lo, aa, d)) * fill.a : 0.0f;
    col = float4(fill.rgb, fill_a);
    if (stroke.a > 0.0f && lw > 0.0f) {
      float sd = abs(d) - lw * 0.5f;
      float sa = (1.0f - smoothstep(-aa, aa, sd)) * stroke.a;
      col.rgb = mix(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0f - sa), 1e-5f));
      col.a = sa + col.a * (1.0f - sa);
    }
  }
  if (col.a <= 0.001f) discard_fragment();
  return float4(col.rgb * col.a, col.a);
}

struct ImgUniforms {
  float4 rect;
  float4 clip;
  float2 res;
  float  scale;
  float  radius;
  float  opacity;
  float  angle;
  float  _pad1;
  float  _pad2;
};

struct ImgOut {
  float4 pos [[position]];
  float2 uv;
  float2 px;
  float2 local;
};

vertex ImgOut img_vs(uint vid [[vertex_id]],
                     constant ImgUniforms &u [[buffer(0)]]) {
  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,
                    (vid & 2u) ? 1.0f : 0.0f);
  ImgOut o;
  o.uv = c;
  float2 half_sz = u.rect.zw * 0.5f;
  float2 center = u.rect.xy + half_sz;
  float2 local_off = (c - 0.5f) * u.rect.zw;
  float2 rot_off = local_off;
  if (abs(u.angle) > 1e-5f) {
    float ca = cos(u.angle);
    float sa = sin(u.angle);
    rot_off = float2(local_off.x * ca - local_off.y * sa,
                     local_off.x * sa + local_off.y * ca);
  }
  float2 lp = center + rot_off;
  o.px = lp;
  o.local = local_off;
  float2 ndc = (lp * u.scale / max(u.res, float2(1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

fragment float4 img_fs(ImgOut in [[stage_in]],
                       constant ImgUniforms &u [[buffer(0)]],
                       texture2d<float> u_tex [[texture(0)]],
                       sampler u_samp [[sampler(0)]]) {
  if (u.clip.z > 0.0f && u.clip.w > 0.0f) {
    if (in.px.x < u.clip.x || in.px.y < u.clip.y
        || in.px.x > u.clip.x + u.clip.z || in.px.y > u.clip.y + u.clip.w)
      discard_fragment();
  }
  float4 texel = u_tex.sample(u_samp, in.uv);
  float mask = u.opacity;
  if (u.radius > 0.0f) {
    float2 half_sz = u.rect.zw * 0.5f;
    float r = min(u.radius, min(half_sz.x, half_sz.y));
    float d = sdRoundBox(in.local, half_sz, r);
    float aa = 0.75f / max(u.scale, 1.0f);
    mask *= 1.0f - smoothstep(-aa, aa, d);
  }
  float4 out_c = texel * mask;
  if (out_c.a <= 0.004f) discard_fragment();
  return out_c;
}

struct LblUniforms {
  float2 res;
  float  scale;
  float  _pad;
};

struct LblOut {
  float4 pos        [[position]];
  float2 uv;
  float2 px;
  float4 col        [[flat]];
  float4 clip       [[flat]];
  float  is_color   [[flat]];
};

vertex LblOut lbl_vs(uint vid [[vertex_id]],
                     uint iid [[instance_id]],
                     constant LblUniforms &u [[buffer(0)]],
                     device const float4 *lcmds [[buffer(1)]]) {
  uint base = iid * 4u;
  float4 rect = lcmds[base + 0u];
  float4 uvr  = lcmds[base + 1u];
  LblOut o;
  o.col = lcmds[base + 2u];
  o.clip = lcmds[base + 3u];
  o.is_color = (uvr.z < 0.0f) ? 1.0f : 0.0f;
  float du = abs(uvr.z);
  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,
                    (vid & 2u) ? 1.0f : 0.0f);
  o.uv = uvr.xy + c * float2(du, uvr.w);
  float2 lp = rect.xy + c * rect.zw;
  o.px = lp;
  float2 ndc = (lp * u.scale / max(u.res, float2(1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

fragment float4 lbl_fs(LblOut in [[stage_in]],
                       texture2d<float> u_tex [[texture(0)]],
                       sampler u_samp [[sampler(0)]]) {
  if (in.clip.z > 0.0f && in.clip.w > 0.0f) {
    if (in.px.x < in.clip.x || in.px.y < in.clip.y
        || in.px.x > in.clip.x + in.clip.z || in.px.y > in.clip.y + in.clip.w)
      discard_fragment();
  }
  float4 t = u_tex.sample(u_samp, in.uv);
  float a = t.a * in.col.a;
  if (a <= 0.004f) discard_fragment();
  return (in.is_color > 0.5f) ? (t * in.col.a) : float4(in.col.rgb * a, a);
}
"""
    )
    return (
        "/* egfx_shaders_msl.h --- Generated Metal MSL shaders (DO NOT EDIT DIRECTLY)\n"
        "   Regenerate with: python3 packages/egfx/native/shaders/compile-spv.py\n"
        "   SPDX-License-Identifier: GPL-3.0-or-later */\n\n"
        "#ifndef EGFX_SHADERS_MSL_H\n"
        "#define EGFX_SHADERS_MSL_H\n\n"
        f"static NSString *const k_egfx_msl_src = {_c_string_literal(msl, objc_nsstring=True)}\n\n"
        "#endif /* EGFX_SHADERS_MSL_H */\n"
    )


def build_hlsl_header() -> str:
    """Generate `providers/egfx_shaders_hlsl.h` for Windows Direct3D 11."""
    hlsl_px = """struct PxOut {
  float4 pos : SV_Position;
  float2 uv  : TEXCOORD0;
};

PxOut px_vs(uint vid : SV_VertexID) {
  float2 p = float2((vid & 1u) ? 1.0f : -1.0f,
                    (vid & 2u) ? 1.0f : -1.0f);
  PxOut o;
  o.pos = float4(p, 0.0f, 1.0f);
  o.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);
  return o;
}

Texture2D    u_tex  : register(t0);
SamplerState u_samp : register(s0);

float4 px_fs(PxOut i) : SV_Target {
  float4 c = u_tex.Sample(u_samp, i.uv);
  return float4(c.rgb * c.a, c.a);
}
"""

    hlsl_d2 = (
        """cbuffer D2Uniforms : register(b0) {
  float2 u_res;
  float  u_scale;
  int    u_base_idx;
};

StructuredBuffer<float4> u_cmds   : register(t0);
StructuredBuffer<float4> u_groups : register(t1);

struct D2Out {
  float4 pos                        : SV_Position;
  nointerpolation float4 v_c0       : TEXCOORD0;
  nointerpolation float4 v_c1       : TEXCOORD1;
  nointerpolation float4 v_c2       : TEXCOORD2;
  nointerpolation float4 v_fill     : TEXCOORD3;
  nointerpolation float4 v_stroke   : TEXCOORD4;
  nointerpolation float4 v_clip     : TEXCOORD5;
  nointerpolation float4 v_gxf      : TEXCOORD6;
  nointerpolation float4 v_gclip    : TEXCOORD7;
  nointerpolation float4 v_gp       : TEXCOORD8;
  nointerpolation float4 v_gc       : TEXCOORD9;
  nointerpolation float4 v_arc      : TEXCOORD10;
  float4 v_pos                      : TEXCOORD11;
};

D2Out d2_vs(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
  D2Out o;
  int idx = u_base_idx + (int)iid;
  uint base = (uint)idx * 9u;
  float4 c0 = u_cmds[base + 0u];
  float4 c1 = u_cmds[base + 1u];
  float4 c2 = u_cmds[base + 2u];
  float4 fill = u_cmds[base + 3u];
  float4 stroke = u_cmds[base + 4u];
  float4 clip = u_cmds[base + 5u];
  float4 c8 = u_cmds[base + 8u];
  uint gslot = (uint)max((int)(c8.x + 0.5f), 0);
  float4 gxf = u_groups[gslot * 2u + 0u];
  float4 gclip = u_groups[gslot * 2u + 1u];
  o.v_c0 = c0;
  o.v_c1 = c1;
  o.v_c2 = c2;
  o.v_fill = fill;
  o.v_stroke = stroke;
  o.v_clip = clip;
  o.v_gxf = gxf;
  o.v_gclip = gclip;
  o.v_gp = float4(0.0f, 0.0f, 0.0f, 0.0f);
  o.v_gc = float4(0.0f, 0.0f, 0.0f, 0.0f);
  o.v_arc = float4(0.0f, 0.0f, 0.0f, 0.0f);
  if (gxf.w <= 0.001f) {
    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
    o.v_pos = float4(0.0f, 0.0f, 0.0f, 0.0f);
    return o;
  }
  float sc = max(u_scale, 0.001f);
  float gsc = max(gxf.z, 0.001f);
  int kind = (int)(c0.x + 0.5f);
  bool crisp_rect = (kind == 1) && !(stroke.a > 0.0f && c2.z > 0.0f);
  float pad = crisp_rect ? 0.0f : (max(c2.z * 0.5f, 0.0f) + 3.0f / gsc);
  float2 log_res = u_res / sc;
  float2 bmin = float2(0.0f, 0.0f);
  float2 bmax = log_res;
  if (kind == 1 || kind == 2) {
    bmin = float2(c0.y, c0.z) - float2(pad, pad);
    bmax = float2(c0.y + c0.w, c0.z + c1.x) + float2(pad, pad);
  } else if (kind == 9) {
    float margin = max(c1.y, 0.5f / gsc) * 2.5f + max(c1.z, 0.0f) + 3.0f / gsc;
    bmin = float2(c0.y, c0.z) - float2(margin, margin);
    bmax = float2(c0.y + c0.w, c0.z + c1.x) + float2(margin, margin);
  } else if (kind == 3 || kind == 7) {
    float r = c0.w + pad;
    bmin = float2(c0.y - r, c0.z - r);
    bmax = float2(c0.y + r, c0.z + r);
  } else if (kind == 4) {
    bmin = min(float2(c0.y, c0.z), float2(c0.w, c1.x)) - float2(pad, pad);
    bmax = max(float2(c0.y, c0.z), float2(c0.w, c1.x)) + float2(pad, pad);
  } else if (kind == 5) {
    float2 p0 = float2(c0.y, c0.z), p1 = float2(c0.w, c1.x);
    float2 p2 = float2(c1.y, c1.z), p3 = float2(c1.w, c2.x);
    bmin = min(min(p0, p1), min(p2, p3)) - float2(pad, pad);
    bmax = max(max(p0, p1), max(p2, p3)) + float2(pad, pad);
  } else if (kind == 6) {
    float2 a = float2(c0.y, c0.z), b = float2(c0.w, c1.x), c = float2(c1.y, c1.z);
    bmin = min(a, min(b, c)) - float2(pad, pad);
    bmax = max(a, max(b, c)) + float2(pad, pad);
  }
  if (clip.z > 0.0f && clip.w > 0.0f) {
    bmin = max(bmin, clip.xy);
    bmax = min(bmax, clip.xy + clip.zw);
    if (bmax.x <= bmin.x || bmax.y <= bmin.y) {
      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
      o.v_pos = float4(0.0f, 0.0f, 0.0f, 0.0f);
      return o;
    }
  }
  float2 wmin = bmin * gxf.z + gxf.xy;
  float2 wmax = bmax * gxf.z + gxf.xy;
  float2 cmin = float2(0.0f, 0.0f);
  float2 cmax = log_res;
  if (gclip.z > 0.0f && gclip.w > 0.0f) {
    cmin = max(cmin, gclip.xy);
    cmax = min(cmax, gclip.xy + gclip.zw);
  }
  wmin = max(wmin, cmin);
  wmax = min(wmax, cmax);
  if (wmax.x <= wmin.x || wmax.y <= wmin.y) {
    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
    o.v_pos = float4(0.0f, 0.0f, 0.0f, 0.0f);
    return o;
  }
  if (crisp_rect) {
    float2 pmin = floor(wmin * sc + float2(0.5f, 0.5f));
    float2 pmax = floor(wmax * sc + float2(0.5f, 0.5f));
    if (pmax.x <= pmin.x && c0.w * gsc * sc < 1.0f) pmax.x = pmin.x + 1.0f;
    if (pmax.y <= pmin.y && c1.x * gsc * sc < 1.0f) pmax.y = pmin.y + 1.0f;
    if (pmax.x <= pmin.x || pmax.y <= pmin.y) {
      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);
      o.v_pos = float4(0.0f, 0.0f, 0.0f, 0.0f);
      return o;
    }
    wmin = pmin / sc;
    wmax = pmax / sc;
  }
  int grad_mode = (int)(c2.w + 0.5f);
  if (grad_mode != 0) {
    float4 gp = u_cmds[base + 6u];
    o.v_gc = u_cmds[base + 7u];
    if (grad_mode == 1) {
      float2 d0 = gp.zw - gp.xy;
      float inv = 1.0f / max(dot(d0, d0), 1e-6f);
      o.v_gp = float4(gp.xy, d0 * inv);
    } else {
      o.v_gp = float4(gp.xy, 1.0f / max(gp.z, 1e-6f), 0.0f);
    }
  }
  if (kind == 7) {
    float sw = clamp(c1.z, 0.0f, 6.2831853f);
    float half_sw = sw * 0.5f;
    float mid = c1.y + half_sw;
    o.v_arc = float4(cos(-mid), sin(-mid), cos(half_sw), sin(half_sw));
  }
  float2 corner = float2((vid & 1u) ? 1.0f : 0.0f,
                         (vid & 2u) ? 1.0f : 0.0f);
  float2 wp = lerp(wmin, wmax, corner);
  float2 lp = (wp - gxf.xy) / gsc;
  o.v_pos = float4(lp, wp);
  float2 ndc = (wp * sc / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

"""
        + _sdf_helpers("hlsl")
        + """
float4 d2_fs(D2Out i) : SV_Target {
  float2 v_px = i.v_pos.xy;
  float2 v_wpx = i.v_pos.zw;
  float4 c0 = i.v_c0;
  float4 c1 = i.v_c1;
  float4 c2 = i.v_c2;
  float4 fill = i.v_fill;
  float4 stroke = i.v_stroke;
  float gsc = max(i.v_gxf.z, 0.001f);
  float gop = i.v_gxf.w;
  int kind = (int)(c0.x + 0.5f);
  bool crisp_rect = (kind == 1) && !(stroke.a > 0.0f && c2.z > 0.0f);
  if (!crisp_rect) {
    if (i.v_gclip.z > 0.0f && i.v_gclip.w > 0.0f) {
      if (v_wpx.x < i.v_gclip.x || v_wpx.y < i.v_gclip.y
          || v_wpx.x > i.v_gclip.x + i.v_gclip.z || v_wpx.y > i.v_gclip.y + i.v_gclip.w)
        discard;
    }
    float4 clip = i.v_clip;
    if (clip.z > 0.0f && clip.w > 0.0f) {
      if (v_px.x < clip.x || v_px.y < clip.y
          || v_px.x > clip.x + clip.z || v_px.y > clip.y + clip.w)
        discard;
    }
  }
  if (kind == 9) {
    float blur = max(c1.y, 0.5f / gsc);
    float spread = c1.z;
    float2 half_sz = max(float2(c0.w, c1.x) * 0.5f + float2(spread, spread), float2(0.5f / gsc, 0.5f / gsc));
    float2 center = float2(c0.y, c0.z) + float2(c0.w, c1.x) * 0.5f;
    float r = min(max(c2.y + spread, 0.0f), min(half_sz.x, half_sz.y));
    float d = sdRoundBox(v_px - center, half_sz, r);
    float sigma = max(blur * 0.55f, 0.5f / gsc);
    float e = exp(-1.6f * clamp(d / sigma, -10.0f, 10.0f));
    float a = fill.a * gop * (e / (1.0f + e));
    if (a <= 0.002f) discard;
    return float4(fill.rgb * a, a);
  }
  int grad_mode = (int)(c2.w + 0.5f);
  if (grad_mode == 1) {
    float t = clamp(dot(v_px - i.v_gp.xy, i.v_gp.zw), 0.0f, 1.0f);
    fill = lerp(fill, i.v_gc, t);
  } else if (grad_mode == 2) {
    float t = clamp(length(v_px - i.v_gp.xy) * i.v_gp.z, 0.0f, 1.0f);
    fill = lerp(fill, i.v_gc, t);
  }
  fill.a *= gop;
  stroke.a *= gop;
  if (crisp_rect) {
    if (fill.a <= 0.001f) discard;
    return float4(fill.rgb * fill.a, fill.a);
  }
  float aa = (0.75f / max(u_scale, 1.0f)) / gsc;
  float lw = c2.z;
  float d = 1e6f;
  bool stroked_only = false;
  if (kind == 1 || kind == 2) {
    float2 half_sz = float2(c0.w, c1.x) * 0.5f;
    float2 center = float2(c0.y, c0.z) + half_sz;
    if (kind == 2 && c2.y < 0.0f) {
      d = sdRoundBox4(v_px - center, half_sz, float4(c1.y, c1.z, c1.w, c2.x));
    } else {
      float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0f;
      d = sdRoundBox(v_px - center, half_sz, r);
    }
  } else if (kind == 3) {
    d = length(v_px - float2(c0.y, c0.z)) - c0.w;
  } else if (kind == 4) {
    d = sdSegment(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x)) - max(lw * 0.5f, 0.5f / gsc);
    stroked_only = true;
  } else if (kind == 5) {
    d = sdCubicApprox(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x),\n                      float2(c1.y, c1.z), float2(c1.w, c2.x)) - max(lw * 0.5f, 0.5f / gsc);
    stroked_only = true;
  } else if (kind == 6) {
    d = sdTriangle(v_px, float2(c0.y, c0.z), float2(c0.w, c1.x), float2(c1.y, c1.z));
  } else if (kind == 7) {
    d = sdArcWedge(v_px - float2(c0.y, c0.z), c0.w, c1.x, c1.z, i.v_arc);
  }
  float4 col = float4(0.0f, 0.0f, 0.0f, 0.0f);
  if (stroked_only) {
    float a = 1.0f - smoothstep(-aa, aa, d);
    col = float4(stroke.rgb, stroke.a * a);
  } else {
    float edge_lo = (kind == 6) ? 0.0f : -aa;
    float fill_a = (fill.a > 0.0f) ? (1.0f - smoothstep(edge_lo, aa, d)) * fill.a : 0.0f;
    col = float4(fill.rgb, fill_a);
    if (stroke.a > 0.0f && lw > 0.0f) {
      float sd = abs(d) - lw * 0.5f;
      float sa = (1.0f - smoothstep(-aa, aa, sd)) * stroke.a;
      col.rgb = lerp(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0f - sa), 1e-5f));
      col.a = sa + col.a * (1.0f - sa);
    }
  }
  if (col.a <= 0.001f) discard;
  return float4(col.rgb * col.a, col.a);
}
"""
    )

    hlsl_img = """cbuffer ImgUniforms : register(b0) {
  float4 u_rect;
  float4 u_clip;
  float2 u_res;
  float  u_scale;
  float  u_radius;
  float  u_opacity;
  float  u_angle;
  float2 u_pad;
};

Texture2D    u_tex  : register(t0);
SamplerState u_samp : register(s0);

struct ImgOut {
  float4 pos   : SV_Position;
  float2 uv    : TEXCOORD0;
  float2 px    : TEXCOORD1;
  float2 local : TEXCOORD2;
};

float sdRoundBox(float2 p, float2 b, float r) {
  float2 q = abs(p) - b + float2(r, r);
  return min(max(q.x, q.y), 0.0f) + length(max(q, float2(0.0f, 0.0f))) - r;
}

ImgOut img_vs(uint vid : SV_VertexID) {
  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,
                    (vid & 2u) ? 1.0f : 0.0f);
  ImgOut o;
  o.uv = c;
  float2 half_sz = u_rect.zw * 0.5f;
  float2 center = u_rect.xy + half_sz;
  float2 local_off = (c - 0.5f) * u_rect.zw;
  float2 rot_off = local_off;
  if (abs(u_angle) > 1e-5f) {
    float ca = cos(u_angle);
    float sa = sin(u_angle);
    rot_off = float2(local_off.x * ca - local_off.y * sa,
                     local_off.x * sa + local_off.y * ca);
  }
  float2 lp = center + rot_off;
  o.px = lp;
  o.local = local_off;
  float2 ndc = (lp * u_scale / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

float4 img_fs(ImgOut i) : SV_Target {
  if (u_clip.z > 0.0f && u_clip.w > 0.0f) {
    if (i.px.x < u_clip.x || i.px.y < u_clip.y
        || i.px.x > u_clip.x + u_clip.z || i.px.y > u_clip.y + u_clip.w)
      discard;
  }
  float4 texel = u_tex.Sample(u_samp, i.uv);
  float mask = u_opacity;
  if (u_radius > 0.0f) {
    float2 half_sz = u_rect.zw * 0.5f;
    float r = min(u_radius, min(half_sz.x, half_sz.y));
    float d = sdRoundBox(i.local, half_sz, r);
    float aa = 0.75f / max(u_scale, 1.0f);
    mask *= 1.0f - smoothstep(-aa, aa, d);
  }
  float4 out_c = texel * mask;
  if (out_c.a <= 0.004f) discard;
  return out_c;
}
"""

    hlsl_lbl = """cbuffer LblUniforms : register(b0) {
  float2 u_res;
  float  u_scale;
  int    u_base_idx;
};

StructuredBuffer<float4> u_lcmds : register(t0);
Texture2D                u_tex   : register(t1);
SamplerState             u_samp  : register(s0);

struct LblOut {
  float4 pos                         : SV_Position;
  float2 uv                          : TEXCOORD0;
  float2 px                          : TEXCOORD1;
  nointerpolation float4 col         : TEXCOORD2;
  nointerpolation float4 clip        : TEXCOORD3;
  nointerpolation float  is_color    : TEXCOORD4;
};

LblOut lbl_vs(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
  uint base = (uint)(u_base_idx + (int)iid) * 4u;
  float4 rect = u_lcmds[base + 0u];
  float4 uvr  = u_lcmds[base + 1u];
  LblOut o;
  o.col = u_lcmds[base + 2u];
  o.clip = u_lcmds[base + 3u];
  o.is_color = (uvr.z < 0.0f) ? 1.0f : 0.0f;
  float du = abs(uvr.z);
  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,
                    (vid & 2u) ? 1.0f : 0.0f);
  o.uv = uvr.xy + c * float2(du, uvr.w);
  float2 lp = rect.xy + c * rect.zw;
  o.px = lp;
  float2 ndc = (lp * u_scale / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;
  ndc.y = -ndc.y;
  o.pos = float4(ndc, 0.0f, 1.0f);
  return o;
}

float4 lbl_fs(LblOut i) : SV_Target {
  if (i.clip.z > 0.0f && i.clip.w > 0.0f) {
    if (i.px.x < i.clip.x || i.px.y < i.clip.y
        || i.px.x > i.clip.x + i.clip.z || i.px.y > i.clip.y + i.clip.w)
      discard;
  }
  float4 t = u_tex.Sample(u_samp, i.uv);
  float a = t.a * i.col.a;
  if (a <= 0.004f) discard;
  return (i.is_color > 0.5f) ? (t * i.col.a) : float4(i.col.rgb * a, a);
}
"""
    return (
        "/* egfx_shaders_hlsl.h --- Generated D3D11 HLSL SM 5.0 shaders (DO NOT EDIT DIRECTLY)\n"
        "   Regenerate with: python3 packages/egfx/native/shaders/compile-spv.py\n"
        "   SPDX-License-Identifier: GPL-3.0-or-later */\n\n"
        "#ifndef EGFX_SHADERS_HLSL_H\n"
        "#define EGFX_SHADERS_HLSL_H\n\n"
        f"static const char k_hlsl_px[] ={_c_string_literal(hlsl_px)}\n\n"
        f"static const char k_hlsl_d2[] ={_c_string_literal(hlsl_d2)}\n\n"
        f"static const char k_hlsl_img[] ={_c_string_literal(hlsl_img)}\n\n"
        f"static const char k_hlsl_lbl[] ={_c_string_literal(hlsl_lbl)}\n\n"
        "#endif /* EGFX_SHADERS_HLSL_H */\n"
    )


def _check_or_write(path: str, content: str, *, check_only: bool) -> bool:
    existing = None
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8") as f:
            existing = f.read()
    if check_only:
        if existing != content:
            sys.stderr.write(f"Shader drift detected in {path}\n")
            return False
        return True
    if existing != content:
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(content)
    return True


def compile_spirv(shaders_dir: str, spv_out_path: str, glslc: str, *, check_only: bool) -> bool:
    lines = [
        "/* egfx_vk_spv.h --- Precompiled Vulkan 1.0 SPIR-V shaders (generated)",
        "   Regenerate with: make -C packages/egfx/native shaders",
        "   SPDX-License-Identifier: GPL-3.0-or-later */",
        "",
        "#ifndef EGFX_VK_SPV_H",
        "#define EGFX_VK_SPV_H",
        "",
        "#include <stdint.h>",
        "",
    ]

    total_bytes = 0
    with tempfile.TemporaryDirectory() as tmp:
        for sym, fname in SHADERS:
            src = os.path.join(shaders_dir, fname)
            spv = os.path.join(tmp, fname + ".spv")
            cmd = [glslc, "--target-env=vulkan1.0", "-O", src, "-o", spv]
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                sys.stderr.write(f"glslc failed on {fname}:\n{res.stderr}\n")
                return False
            with open(spv, "rb") as f:
                data = f.read()
            if len(data) % 4 != 0:
                sys.stderr.write(f"Invalid SPIR-V length for {fname}: {len(data)}\n")
                return False
            words = struct.unpack(f"<{len(data) // 4}I", data)
            total_bytes += len(data)
            lines.append(f"static const uint32_t k_spv_{sym}[{len(words)}] = {{")
            for i in range(0, len(words), 8):
                chunk = ", ".join(f"0x{w:08x}u" for w in words[i : i + 8])
                lines.append(f"\t{chunk},")
            lines.append("};")
            lines.append("")

    lines.append("#endif /* EGFX_VK_SPV_H */")
    lines.append("")
    content = "\n".join(lines)
    if not _check_or_write(spv_out_path, content, check_only=check_only):
        return False
    if not check_only:
        print(f"Wrote {spv_out_path} ({len(SHADERS)} shaders, {total_bytes} bytes total)")
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true",
                    help="verify generated GLSL, MSL, and HLSL files have zero drift")
    ap.add_argument("--no-spv", action="store_true",
                    help="skip glslc SPIR-V compilation")
    args = ap.parse_args()

    shaders_dir = os.path.dirname(os.path.abspath(__file__))
    prov_dir = os.path.normpath(os.path.join(shaders_dir, "..", "providers"))
    msl_path = os.path.join(prov_dir, "egfx_shaders_msl.h")
    hlsl_path = os.path.join(prov_dir, "egfx_shaders_hlsl.h")
    spv_path = os.path.join(prov_dir, "egfx_vk_spv.h")

    ok = True
    for fname, content in build_glsl_sources().items():
        if not _check_or_write(os.path.join(shaders_dir, fname), content, check_only=args.check):
            ok = False
    if not _check_or_write(msl_path, build_msl_header(), check_only=args.check):
        ok = False
    if not _check_or_write(hlsl_path, build_hlsl_header(), check_only=args.check):
        ok = False

    if not ok:
        return 1

    if args.check or args.no_spv:
        if args.check and not os.path.exists(spv_path):
            sys.stderr.write(f"Missing precompiled SPIR-V header: {spv_path}\n")
            return 1
        return 0

    glslc_env = os.environ.get("GLSLC", "glslc")
    glslc_bin = shutil.which(glslc_env) or shutil.which("/opt/homebrew/bin/glslc")
    if not glslc_bin:
        sys.stderr.write(f"glslc not found ({glslc_env}); pass --no-spv to emit source headers only.\n")
        return 1
    if not compile_spirv(shaders_dir, spv_path, glslc_bin, check_only=False):
        return 1
    print(f"Synced {msl_path} and {hlsl_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
