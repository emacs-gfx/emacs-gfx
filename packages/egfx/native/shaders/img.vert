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
