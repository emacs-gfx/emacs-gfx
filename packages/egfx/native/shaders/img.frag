#version 450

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
