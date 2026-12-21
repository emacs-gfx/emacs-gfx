#version 450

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
