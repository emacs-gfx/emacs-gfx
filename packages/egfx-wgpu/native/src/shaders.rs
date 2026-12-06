//! Shared WGSL shader prelude and curated real-time 3D / volumetric GPU presets.

/// Standard uniform layout and full-screen triangle vertex shader prepended
/// automatically when a user supplies only `@fragment fn fs_main(...)`.
pub const WGSL_PRELUDE: &str = r#"
struct Uniforms {
    resolution: vec2<f32>,
    time: f32,
    dt: f32,
    mouse: vec4<f32>,
    camera: vec4<f32>,
    params: vec4<f32>,
};

@group(0) @binding(0)
var<uniform> u: Uniforms;

struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vid: u32) -> VsOut {
    var p = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -3.0),
        vec2<f32>( 3.0,  1.0),
        vec2<f32>(-1.0,  1.0)
    );
    var out: VsOut;
    let xy = p[vid];
    out.pos = vec4<f32>(xy, 0.0, 1.0);
    out.uv = vec2<f32>(xy.x * 0.5 + 0.5, 0.5 - xy.y * 0.5);
    return out;
}
"#;

/// Preset 1: Real-time 3D Raymarched Iridescent Obsidian & Glass Torus Sculpture
/// with studio rim lighting, thin-film iridescence, soft floor shadows, and
/// interactive 3D orbit camera.
pub const SHADER_CRYSTAL: &str = r#"
fn rot2(a: f32) -> mat2x2<f32> {
    let s = sin(a);
    let c = cos(a);
    return mat2x2<f32>(c, -s, s, c);
}

fn smin(a: f32, b: f32, k: f32) -> f32 {
    let h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * h * k * (1.0 / 6.0);
}

fn sd_torus(p: vec3<f32>, t: vec2<f32>) -> f32 {
    let q = vec2<f32>(length(p.xz) - t.x, p.y);
    return length(q) - t.y;
}

fn sd_octahedron(p_in: vec3<f32>, s: f32) -> f32 {
    let p = abs(p_in);
    return (p.x + p.y + p.z - s) * 0.57735027;
}

fn hit_bounding_sphere(ro: vec3<f32>, rd: vec3<f32>, radius: f32) -> vec2<f32> {
    let b = dot(ro, rd);
    let c = dot(ro, ro) - radius * radius;
    let h = b * b - c;
    if (h < 0.0) {
        return vec2<f32>(-1.0, -1.0);
    }
    let s = sqrt(h);
    return vec2<f32>(-b - s, -b + s);
}

fn map_sculpture(p: vec3<f32>) -> vec2<f32> {
    let t = u.time * 0.55;

    // Floating twisted sculpture
    var q = p - vec3<f32>(0.0, 0.08 * sin(t * 1.4), 0.0);
    let r1 = rot2(t * 0.55);
    q = vec3<f32>(r1 * q.xz, q.y).xzy;
    let r2 = rot2(0.38 * sin(t * 0.7));
    q = vec3<f32>(q.x, (r2 * q.yz).x, (r2 * q.yz).y);

    // Twist outer ring gently around Y
    let tw = rot2(q.y * 0.65 + sin(t * 0.9) * 0.45);
    let qt = vec3<f32>(tw * q.xz, q.y).xzy;

    let ring_a = sd_torus(qt, vec2<f32>(0.96, 0.24));
    let q_perp = vec3<f32>(q.x, q.z, q.y);
    let ring_b = sd_torus(q_perp, vec2<f32>(0.68, 0.14));

    // Faceted inner core
    let rc = rot2(-t * 1.1);
    let qc = vec3<f32>(rc * q.xz, q.y).xzy;
    let core = sd_octahedron(qc, 0.48) - 0.03;

    // Orbiting satellite spheres
    var sat = 1e5;
    for (var i: i32 = 0; i < 3; i = i + 1) {
        let ang = t * 1.1 + f32(i) * 2.0943951;
        let sp = vec3<f32>(cos(ang) * 1.42, sin(ang * 1.5) * 0.34, sin(ang) * 1.42);
        sat = min(sat, length(p - sp) - 0.11);
    }

    let sculpt = smin(smin(ring_a, ring_b, 0.24), core, 0.16);
    if (sat < sculpt) {
        return vec2<f32>(sat, 2.0);
    }
    return vec2<f32>(sculpt, 1.0);
}

fn map_scene(p: vec3<f32>) -> vec2<f32> {
    let floor_d = p.y + 1.38;
    let sc = map_sculpture(p);
    if (floor_d < sc.x) {
        return vec2<f32>(floor_d, 3.0);
    }
    return sc;
}

fn calc_normal(p: vec3<f32>) -> vec3<f32> {
    let e = vec2<f32>(0.0014, -0.0014);
    return normalize(
        e.xyy * map_sculpture(p + e.xyy).x +
        e.yyx * map_sculpture(p + e.yyx).x +
        e.yxy * map_sculpture(p + e.yxy).x +
        e.xxx * map_sculpture(p + e.xxx).x
    );
}

fn soft_shadow(ro: vec3<f32>, rd: vec3<f32>, mint: f32, maxt: f32, k: f32) -> f32 {
    let bs = hit_bounding_sphere(ro, rd, 1.95);
    if (bs.y < mint) {
        return 1.0;
    }
    var res = 1.0;
    var t = max(mint, bs.x);
    let tend = min(maxt, bs.y);
    for (var i: i32 = 0; i < 20; i = i + 1) {
        let h = map_sculpture(ro + rd * t).x;
        res = min(res, k * h / max(t, 0.02));
        t = t + clamp(h, 0.03, 0.28);
        if (res < 0.008 || t > tend) {
            break;
        }
    }
    return clamp(res, 0.0, 1.0);
}

fn calc_ao(pos: vec3<f32>, nor: vec3<f32>) -> f32 {
    var occ = 0.0;
    var sca = 1.0;
    for (var i: i32 = 0; i < 4; i = i + 1) {
        let h = 0.025 + 0.14 * f32(i) / 3.0;
        let d = map_scene(pos + h * nor).x;
        occ = occ + (h - d) * sca;
        sca = sca * 0.85;
    }
    return clamp(1.0 - 2.4 * occ, 0.0, 1.0);
}

fn iridescence(cos_theta: f32) -> vec3<f32> {
    let phase = 6.28318 * (cos_theta * 1.15 + vec3<f32>(0.0, 0.33, 0.67));
    return 0.55 + 0.45 * cos(phase);
}

fn env_studio(rd: vec3<f32>) -> vec3<f32> {
    let up = clamp(rd.y * 0.5 + 0.5, 0.0, 1.0);
    var col = mix(vec3<f32>(0.018, 0.024, 0.042), vec3<f32>(0.055, 0.085, 0.145), up);
    // Soft studio overhead strip light
    let key_l = normalize(vec3<f32>(0.55, 0.72, 0.42));
    let rim_l = normalize(vec3<f32>(-0.72, 0.45, -0.52));
    col = col + vec3<f32>(1.15, 0.96, 0.82) * pow(max(dot(rd, key_l), 0.0), 18.0) * 0.75;
    col = col + vec3<f32>(0.24, 0.76, 1.00) * pow(max(dot(rd, rim_l), 0.0), 12.0) * 0.65;
    return col;
}

fn aces_tonemap(x: vec3<f32>) -> vec3<f32> {
    let a = 2.51;
    let b = 0.03;
    let c = 2.43;
    let d = 0.59;
    let e = 0.14;
    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), vec3<f32>(0.0), vec3<f32>(1.0));
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let frag = vec2<f32>(in.uv.x, 1.0 - in.uv.y);
    let aspect = u.resolution.x / max(u.resolution.y, 1.0);
    let p = vec2<f32>((frag.x - 0.5) * 2.0 * aspect, (frag.y - 0.5) * 2.0);

    // Interactive orbit camera (drag = yaw/pitch, wheel = zoom)
    let yaw = u.camera.x + u.time * 0.14;
    let pitch = clamp(u.camera.y + 0.24, -0.35, 1.15);
    let dist = clamp(3.85 / max(u.camera.z, 0.35), 2.1, 7.5);

    let ro = vec3<f32>(
        cos(pitch) * sin(yaw) * dist,
        sin(pitch) * dist + 0.12,
        cos(pitch) * cos(yaw) * dist
    );
    let ta = vec3<f32>(0.0, -0.05, 0.0);
    let ww = normalize(ta - ro);
    let uu = normalize(cross(ww, vec3<f32>(0.0, 1.0, 0.0)));
    let vv = cross(uu, ww);
    let rd = normalize(p.x * uu + p.y * vv + 1.85 * ww);

    // Analytic floor intersection (y = -1.38) + bounding-sphere sculpture raymarch
    var t = 24.0;
    var mat = -1.0;
    if (rd.y < -0.0005) {
        let tf = (-1.38 - ro.y) / rd.y;
        if (tf > 0.0 && tf < t) {
            t = tf;
            mat = 3.0;
        }
    }
    let bs = hit_bounding_sphere(ro, rd, 1.95);
    if (bs.y > 0.0 && bs.x < t) {
        var tm = max(0.0, bs.x);
        let tmax = min(bs.y, t);
        for (var i: i32 = 0; i < 56; i = i + 1) {
            let h = map_sculpture(ro + rd * tm);
            if (h.x < 0.0014) {
                t = tm;
                mat = h.y;
                break;
            }
            tm = tm + h.x * 0.94;
            if (tm > tmax) {
                break;
            }
        }
    }

    var col = env_studio(rd);

    if (mat > 0.0) {
        let pos = ro + rd * t;
        let nor = select(calc_normal(pos), vec3<f32>(0.0, 1.0, 0.0), mat > 2.5);
        let refl = reflect(rd, nor);
        let ao = select(calc_ao(pos, nor), 1.0, mat > 2.5);
        let fresnel = pow(1.0 - max(dot(-rd, nor), 0.0), 4.0);

        let key_dir = normalize(vec3<f32>(0.55, 0.78, 0.42));
        let rim_dir = normalize(vec3<f32>(-0.72, 0.45, -0.52));
        let sh = soft_shadow(pos + nor * 0.006, key_dir, 0.02, 8.0, 14.0);

        if (mat < 1.5) {
            // Obsidian glass sculpture with thin-film iridescence
            let base = vec3<f32>(0.035, 0.048, 0.082);
            let irid = iridescence(max(dot(-rd, nor), 0.0) + 0.15 * sin(pos.y * 3.0 + u.time));
            let diff = max(dot(nor, key_dir), 0.0) * sh;
            let spec_k = pow(max(dot(refl, key_dir), 0.0), 64.0) * sh;
            let spec_r = pow(max(dot(refl, rim_dir), 0.0), 28.0);
            let env = env_studio(refl);

            col = base * (0.28 + 0.85 * diff) * ao;
            col = col + env * mix(vec3<f32>(0.35), irid, 0.72) * (0.35 + 0.95 * fresnel);
            col = col + vec3<f32>(1.05, 0.94, 0.84) * spec_k * 1.45;
            col = col + vec3<f32>(0.30, 0.82, 1.00) * spec_r * 0.85;
            // Subtle warm inner core glow near origin
            let core_glow = exp(-length(pos) * 2.2);
            col = col + vec3<f32>(0.96, 0.44, 0.56) * core_glow * 0.42;
        } else if (mat < 2.5) {
            // Luminous pearl / gold satellites
            let env = env_studio(refl);
            let spec = pow(max(dot(refl, key_dir), 0.0), 48.0);
            col = vec3<f32>(0.95, 0.74, 0.48) * (0.35 + 0.65 * max(dot(nor, key_dir), 0.0)) * ao;
            col = col + env * 0.55 + vec3<f32>(1.0, 0.95, 0.88) * spec * 1.2 + vec3<f32>(0.32, 0.78, 1.0) * fresnel * 0.7;
        } else {
            // Reflective architectural studio floor with subtle circular grid
            let r_floor = length(pos.xz);
            let ring_line = smoothstep(0.025, 0.0, abs(fract(r_floor * 0.75) - 0.5) - 0.47);
            let grid_xy = abs(fract(pos.xz * 0.5 + 0.5) - 0.5);
            let grid_line = smoothstep(0.02, 0.0, min(grid_xy.x, grid_xy.y));
            let fade = exp(-r_floor * 0.24);

            var floor_col = vec3<f32>(0.022, 0.028, 0.044);
            floor_col = floor_col + vec3<f32>(0.12, 0.24, 0.36) * (grid_line * 0.22 + ring_line * 0.15) * fade;

            // Approximate studio floor reflection of sculpture glow
            let under_glow = exp(-r_floor * 0.95);
            let env = env_studio(refl);
            col = floor_col * (0.35 + 0.65 * sh) * ao;
            col = col + env * fresnel * 0.42 * fade;
            col = col + vec3<f32>(0.16, 0.56, 0.86) * under_glow * 0.22 * sh;
            col = mix(env_studio(rd), col, fade);
        }
    }

    // Subtle vignette & ACES filmic tone mapping
    let vig = 1.0 - 0.28 * dot(frag - 0.5, frag - 0.5) * 2.0;
    col = aces_tonemap(col * vig * 1.18);
    col = pow(col, vec3<f32>(1.0 / 2.2));
    return vec4<f32>(col, 1.0);
}
"#;

/// Preset 2: Volumetric Domain-Warped Cosmic Aurora / Nebula Shader.
pub const SHADER_NEBULA: &str = r#"
fn hash21(p_in: vec2<f32>) -> f32 {
    var p = fract(p_in * vec2<f32>(234.34, 435.345));
    p = p + dot(p, p + 34.23);
    return fract(p.x * p.y);
}

fn noise(p: vec2<f32>) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let u2 = f * f * (3.0 - 2.0 * f);
    let a = hash21(i);
    let b = hash21(i + vec2<f32>(1.0, 0.0));
    let c = hash21(i + vec2<f32>(0.0, 1.0));
    let d = hash21(i + vec2<f32>(1.0, 1.0));
    return mix(mix(a, b, u2.x), mix(c, d, u2.x), u2.y);
}

fn fbm(p_in: vec2<f32>) -> f32 {
    var p = p_in;
    var v = 0.0;
    var a = 0.5;
    let m = mat2x2<f32>(0.80, -0.60, 0.60, 0.80);
    for (var i: i32 = 0; i < 5; i = i + 1) {
        v = v + a * noise(p);
        p = m * p * 2.02 + vec2<f32>(1.7, 9.2);
        a = a * 0.5;
    }
    return v;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let aspect = u.resolution.x / max(u.resolution.y, 1.0);
    var p = vec2<f32>((in.uv.x - 0.5) * aspect, in.uv.y - 0.5) * (2.2 / max(u.camera.z, 0.4));
    p = p + vec2<f32>(u.camera.x * 0.35, -u.camera.y * 0.35);
    let t = u.time * 0.22;

    let q = vec2<f32>(
        fbm(p + vec2<f32>(0.0, 0.0) + t * 0.4),
        fbm(p + vec2<f32>(5.2, 1.3) - t * 0.3)
    );
    let r = vec2<f32>(
        fbm(p + 3.2 * q + vec2<f32>(1.7, 9.2) + 0.35 * t),
        fbm(p + 3.2 * q + vec2<f32>(8.3, 2.8) - 0.28 * t)
    );
    let f = fbm(p + 2.8 * r);
    let band = smoothstep(0.32, 0.82, f);

    var col = vec3<f32>(0.006, 0.009, 0.022);
    col = mix(col, vec3<f32>(0.025, 0.16, 0.34), band * band);
    col = col + vec3<f32>(0.06, 0.68, 0.62) * pow(clamp(length(q) - 0.32, 0.0, 1.0), 2.0) * 0.72;
    col = col + vec3<f32>(0.88, 0.22, 0.48) * pow(clamp(r.x * r.y, 0.0, 1.0), 2.1) * 0.78;
    col = col + vec3<f32>(0.98, 0.78, 0.42) * pow(clamp(f, 0.0, 1.0), 5.0) * 0.65;

    // Crisp circular sub-pixel parallax stars
    let suv = in.uv * vec2<f32>(aspect, 1.0) * 85.0;
    let scell = floor(suv);
    let sloc = fract(suv) - 0.5;
    let st = hash21(scell);
    if (st > 0.945) {
        let jitter = vec2<f32>(hash21(scell + 13.7), hash21(scell + 41.3)) - 0.5;
        let d = length(sloc - jitter * 0.65);
        let core = smoothstep(0.14, 0.02, d);
        let tw = 0.55 + 0.45 * sin(u.time * 2.8 + st * 400.0);
        col = col + vec3<f32>(0.88, 0.94, 1.0) * core * tw * 1.1;
    }

    col = col / (col + vec3<f32>(0.72));
    col = pow(clamp(col, vec3<f32>(0.0), vec3<f32>(1.0)), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(col, 1.0);
}
"#;

/// Preset 3: Real-time 3D Raymarched Alpine Terrain at Golden Hour.
pub const SHADER_TERRAIN: &str = r#"
fn h21(p_in: vec2<f32>) -> f32 {
    var p = fract(p_in * vec2<f32>(127.1, 311.7));
    p = p + dot(p, p + 19.19);
    return fract(p.x * p.y);
}

fn vnoise(p: vec2<f32>) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let s = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(h21(i), h21(i + vec2<f32>(1.0, 0.0)), s.x),
        mix(h21(i + vec2<f32>(0.0, 1.0)), h21(i + vec2<f32>(1.0, 1.0)), s.x),
        s.y
    );
}

fn terrain_h(xz: vec2<f32>) -> f32 {
    var p = xz * 0.34;
    var h = 0.0;
    var amp = 1.15;
    let m = mat2x2<f32>(0.80, -0.60, 0.60, 0.80);
    for (var i: i32 = 0; i < 6; i = i + 1) {
        let n = 1.0 - abs(vnoise(p) * 2.0 - 1.0);
        h = h + n * n * amp;
        p = m * p * 2.06 + vec2<f32>(3.1, 1.7);
        amp = amp * 0.48;
    }
    return h - 1.1;
}

fn terrain_norm(p: vec3<f32>, t: f32) -> vec3<f32> {
    let e = 0.0025 * t;
    let h0 = terrain_h(p.xz);
    let hx = terrain_h(p.xz + vec2<f32>(e, 0.0));
    let hz = terrain_h(p.xz + vec2<f32>(0.0, e));
    return normalize(vec3<f32>(h0 - hx, e, h0 - hz));
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let frag = vec2<f32>(in.uv.x, 1.0 - in.uv.y);
    let aspect = u.resolution.x / max(u.resolution.y, 1.0);
    let uv = vec2<f32>((frag.x - 0.5) * 2.0 * aspect, (frag.y - 0.5) * 2.0);

    let ro = vec3<f32>(u.camera.x * 2.0, 2.35 + u.camera.y * 1.2, u.time * 0.9);
    let ta = ro + vec3<f32>(sin(u.camera.x * 0.5) * 1.2, -0.45, 3.0);
    let ww = normalize(ta - ro);
    let uu = normalize(cross(ww, vec3<f32>(0.0, 1.0, 0.0)));
    let vv = cross(uu, ww);
    let rd = normalize(uv.x * uu + uv.y * vv + 1.65 * ww);

    let sun = normalize(vec3<f32>(0.65, 0.24, 0.72));
    var sky = mix(vec3<f32>(0.88, 0.56, 0.36), vec3<f32>(0.08, 0.16, 0.34), clamp(rd.y * 2.2 + 0.18, 0.0, 1.0));
    sky = sky + vec3<f32>(1.0, 0.72, 0.42) * pow(max(dot(rd, sun), 0.0), 16.0) * 0.75;

    var t = 0.2;
    var hit = false;
    for (var i: i32 = 0; i < 96; i = i + 1) {
        let pos = ro + rd * t;
        let h = pos.y - terrain_h(pos.xz);
        if (h < 0.004 * t) {
            hit = true;
            break;
        }
        t = t + h * 0.46;
        if (t > 42.0) {
            break;
        }
    }

    var col = sky;
    if (hit) {
        let pos = ro + rd * t;
        let nor = terrain_norm(pos, t);
        let diff = max(dot(nor, sun), 0.0);
        let snow = smoothstep(0.62, 0.88, nor.y) * smoothstep(0.25, 0.85, pos.y);
        let rock = mix(vec3<f32>(0.10, 0.12, 0.16), vec3<f32>(0.24, 0.21, 0.19), vnoise(pos.xz * 2.0));
        let albedo = mix(rock, vec3<f32>(0.86, 0.90, 0.95), snow);
        let lit = albedo * (vec3<f32>(1.15, 0.82, 0.55) * diff + vec3<f32>(0.16, 0.24, 0.38) * (0.4 + 0.6 * nor.y));
        let fog = 1.0 - exp(-t * 0.048);
        col = mix(lit, sky, fog);
    }

    col = col / (col + vec3<f32>(0.78));
    col = pow(clamp(col, vec3<f32>(0.0), vec3<f32>(1.0)), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(col, 1.0);
}
"#;

pub fn preset_source(name: &str) -> Option<&'static str> {
    match name {
        "crystal" | "default" | "" => Some(SHADER_CRYSTAL),
        "nebula" | "aurora" => Some(SHADER_NEBULA),
        "terrain" | "alpine" => Some(SHADER_TERRAIN),
        _ => None,
    }
}

/// Assemble a complete WGSL module: if `user_src` already declares `@vertex`,
/// compile it verbatim; otherwise prepend `WGSL_PRELUDE`.
pub fn assemble_wgsl(user_src: &str) -> String {
    if user_src.contains("@vertex") {
        user_src.to_string()
    } else {
        let mut s = String::with_capacity(WGSL_PRELUDE.len() + user_src.len() + 2);
        s.push_str(WGSL_PRELUDE);
        s.push('\n');
        s.push_str(user_src);
        s
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_valid_wgsl(label: &str, src: &str) {
        let module = wgpu::naga::front::wgsl::parse_str(src)
            .unwrap_or_else(|e| panic!("WGSL parse failed for {label}: {}", e.emit_to_string(src)));
        let mut validator = wgpu::naga::valid::Validator::new(
            wgpu::naga::valid::ValidationFlags::all(),
            wgpu::naga::valid::Capabilities::all(),
        );
        validator
            .validate(&module)
            .unwrap_or_else(|e| panic!("WGSL validation failed for {label}: {e}"));
        let entries: Vec<&str> = module.entry_points.iter().map(|e| e.name.as_str()).collect();
        assert!(entries.contains(&"vs_main"), "{label} missing vs_main");
        assert!(entries.contains(&"fs_main"), "{label} missing fs_main");
    }

    #[test]
    fn preset_lookup_aliases_and_unknown() {
        assert_eq!(preset_source("crystal"), Some(SHADER_CRYSTAL));
        assert_eq!(preset_source("default"), Some(SHADER_CRYSTAL));
        assert_eq!(preset_source(""), Some(SHADER_CRYSTAL));
        assert_eq!(preset_source("nebula"), Some(SHADER_NEBULA));
        assert_eq!(preset_source("aurora"), Some(SHADER_NEBULA));
        assert_eq!(preset_source("terrain"), Some(SHADER_TERRAIN));
        assert_eq!(preset_source("alpine"), Some(SHADER_TERRAIN));
        assert_eq!(preset_source("nonexistent"), None);
    }

    #[test]
    fn assemble_wgsl_prepends_prelude_only_when_vertex_absent() {
        let frag_only = "@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return vec4<f32>(1.0); }";
        let assembled = assemble_wgsl(frag_only);
        assert!(assembled.starts_with(WGSL_PRELUDE));
        assert_valid_wgsl("frag_only", &assembled);

        let full_custom = "@vertex fn vs_main() -> @builtin(position) vec4<f32> { return vec4<f32>(0.0, 0.0, 0.0, 1.0); }\n@fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }";
        assert_eq!(assemble_wgsl(full_custom), full_custom);
        assert_valid_wgsl("full_custom", &assemble_wgsl(full_custom));
    }

    #[test]
    fn all_builtin_shader_presets_validate_with_naga() {
        for (name, src) in [
            ("crystal", SHADER_CRYSTAL),
            ("nebula", SHADER_NEBULA),
            ("terrain", SHADER_TERRAIN),
        ] {
            let full = assemble_wgsl(src);
            assert_valid_wgsl(name, &full);
        }
    }
}
