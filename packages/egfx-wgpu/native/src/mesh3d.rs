//! Hardware Depth-Buffered 3D Mesh Renderer for `egfx-wgpu` (and reusable by
//! downstream Rust 3D engines such as Bevy ECS via `egfx-wgpu-core` `rlib`).

use bytemuck::{Pod, Zeroable};

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct MeshVertex {
    pub pos: [f32; 3],
    pub normal: [f32; 3],
    pub color: [f32; 3],
}

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct MeshUniforms {
    pub view_proj: [[f32; 4]; 4],
    pub model: [[f32; 4]; 4],
    pub light_dir: [f32; 4],
    pub cam_pos: [f32; 4],
}

const MESH3D_WGSL: &str = r#"
struct MeshU {
    view_proj: mat4x4<f32>,
    model: mat4x4<f32>,
    light_dir: vec4<f32>,
    cam_pos: vec4<f32>,
};

@group(0) @binding(0) var<uniform> u: MeshU;

struct VIn {
    @location(0) pos: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) color: vec3<f32>,
};

struct VOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) world_pos: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) color: vec3<f32>,
};

@vertex
fn vs_main(v: VIn) -> VOut {
    let wp = (u.model * vec4<f32>(v.pos, 1.0)).xyz;
    let wn = normalize((u.model * vec4<f32>(v.normal, 0.0)).xyz);
    var out: VOut;
    out.clip = u.view_proj * vec4<f32>(wp, 1.0);
    out.world_pos = wp;
    out.normal = wn;
    out.color = v.color;
    return out;
}

@fragment
fn fs_main(in: VOut) -> @location(0) vec4<f32> {
    let n = normalize(in.normal);
    let l = normalize(u.light_dir.xyz);
    let v = normalize(u.cam_pos.xyz - in.world_pos);
    let h = normalize(l + v);
    let diff = max(dot(n, l), 0.0);
    let hemi = mix(vec3<f32>(0.10, 0.14, 0.24), vec3<f32>(0.36, 0.44, 0.62), n.y * 0.5 + 0.5);
    let spec = pow(max(dot(n, h), 0.0), 42.0) * 0.45;
    let rim = pow(1.0 - max(dot(n, v), 0.0), 3.0) * 0.22;
    let lit = in.color * (hemi + vec3<f32>(1.05, 0.98, 0.90) * diff)
            + vec3<f32>(0.85, 0.92, 1.0) * (spec + rim);
    let mapped = lit / (lit + vec3<f32>(0.65));
    let gamma = pow(clamp(mapped, vec3<f32>(0.0), vec3<f32>(1.0)), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(gamma, 1.0);
}
"#;

pub fn mat4_mul(a: [[f32; 4]; 4], b: [[f32; 4]; 4]) -> [[f32; 4]; 4] {
    let mut out = [[0.0f32; 4]; 4];
    for c in 0..4 {
        for r in 0..4 {
            out[c][r] = a[0][r] * b[c][0]
                + a[1][r] * b[c][1]
                + a[2][r] * b[c][2]
                + a[3][r] * b[c][3];
        }
    }
    out
}

pub fn mat4_perspective(fov_y_rad: f32, aspect: f32, near: f32, far: f32) -> [[f32; 4]; 4] {
    let f = 1.0 / (fov_y_rad * 0.5).tan();
    let nf = 1.0 / (near - far);
    [
        [f / aspect.max(0.01), 0.0, 0.0, 0.0],
        [0.0, f, 0.0, 0.0],
        [0.0, 0.0, far * nf, -1.0],
        [0.0, 0.0, near * far * nf, 0.0],
    ]
}

pub fn mat4_look_at(eye: [f32; 3], target: [f32; 3], up: [f32; 3]) -> [[f32; 4]; 4] {
    let sub = |a: [f32; 3], b: [f32; 3]| [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
    let dot = |a: [f32; 3], b: [f32; 3]| a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    let norm = |a: [f32; 3]| {
        let l = dot(a, a).sqrt().max(1e-6);
        [a[0] / l, a[1] / l, a[2] / l]
    };
    let cross = |a: [f32; 3], b: [f32; 3]| {
        [
            a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0],
        ]
    };
    let f = norm(sub(target, eye));
    let s = norm(cross(f, up));
    let u = cross(s, f);
    [
        [s[0], u[0], -f[0], 0.0],
        [s[1], u[1], -f[1], 0.0],
        [s[2], u[2], -f[2], 0.0],
        [-dot(s, eye), -dot(u, eye), dot(f, eye), 1.0],
    ]
}

pub fn mat4_trs(pos: [f32; 3], yaw: f32, pitch: f32, scale: [f32; 3]) -> [[f32; 4]; 4] {
    let (sy, cy) = yaw.sin_cos();
    let (sp, cp) = pitch.sin_cos();
    let r00 = cy * scale[0];
    let r01 = sy * sp * scale[1];
    let r02 = sy * cp * scale[2];
    let r10 = 0.0;
    let r11 = cp * scale[1];
    let r12 = -sp * scale[2];
    let r20 = -sy * scale[0];
    let r21 = cy * sp * scale[1];
    let r22 = cy * cp * scale[2];
    [
        [r00, r10, r20, 0.0],
        [r01, r11, r21, 0.0],
        [r02, r12, r22, 0.0],
        [pos[0], pos[1], pos[2], 1.0],
    ]
}

/// Append an axis-aligned shaded box into (verts, indices) for procedural 3D scenes.
pub fn push_box(
    verts: &mut Vec<MeshVertex>,
    indices: &mut Vec<u32>,
    center: [f32; 3],
    half: [f32; 3],
    color: [f32; 3],
) {
    let faces: [([f32; 3], [[f32; 3]; 4]); 6] = [
        ([0.0, 0.0, 1.0], [[-1.0, -1.0, 1.0], [1.0, -1.0, 1.0], [1.0, 1.0, 1.0], [-1.0, 1.0, 1.0]]),
        ([0.0, 0.0, -1.0], [[1.0, -1.0, -1.0], [-1.0, -1.0, -1.0], [-1.0, 1.0, -1.0], [1.0, 1.0, -1.0]]),
        ([1.0, 0.0, 0.0], [[1.0, -1.0, 1.0], [1.0, -1.0, -1.0], [1.0, 1.0, -1.0], [1.0, 1.0, 1.0]]),
        ([-1.0, 0.0, 0.0], [[-1.0, -1.0, -1.0], [-1.0, -1.0, 1.0], [-1.0, 1.0, 1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, 1.0, 0.0], [[-1.0, 1.0, 1.0], [1.0, 1.0, 1.0], [1.0, 1.0, -1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, -1.0, 0.0], [[-1.0, -1.0, -1.0], [1.0, -1.0, -1.0], [1.0, -1.0, 1.0], [-1.0, -1.0, 1.0]]),
    ];
    for (n, corners) in faces {
        let base = verts.len() as u32;
        for c in corners {
            verts.push(MeshVertex {
                pos: [
                    center[0] + c[0] * half[0],
                    center[1] + c[1] * half[1],
                    center[2] + c[2] * half[2],
                ],
                normal: n,
                color,
            });
        }
        indices.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
    }
}

pub fn build_default_3d_scene() -> (Vec<MeshVertex>, Vec<u32>) {
    let mut v = Vec::new();
    let mut idx = Vec::new();
    // Stepped isometric plinth + glowing floating pillars
    push_box(&mut v, &mut idx, [0.0, -1.15, 0.0], [3.2, 0.15, 3.2], [0.16, 0.21, 0.30]);
    push_box(&mut v, &mut idx, [0.0, -0.85, 0.0], [2.1, 0.15, 2.1], [0.22, 0.28, 0.40]);
    // Central architectural monolith + cyan/amber accents
    push_box(&mut v, &mut idx, [0.0, 0.25, 0.0], [0.75, 0.95, 0.75], [0.22, 0.72, 0.96]);
    push_box(&mut v, &mut idx, [1.45, -0.15, 1.15], [0.42, 0.55, 0.42], [0.96, 0.56, 0.24]);
    push_box(&mut v, &mut idx, [-1.45, 0.05, 1.05], [0.38, 0.75, 0.38], [0.32, 0.85, 0.62]);
    push_box(&mut v, &mut idx, [-1.25, -0.25, -1.35], [0.46, 0.45, 0.46], [0.75, 0.46, 0.96]);
    push_box(&mut v, &mut idx, [1.30, 0.15, -1.25], [0.35, 0.85, 0.35], [0.98, 0.82, 0.30]);
    (v, idx)
}

/// Compute reusable GPU buffer capacity with geometric growth, aligned to
/// `wgpu::COPY_BUFFER_ALIGNMENT` (4 bytes). Returns `current` unchanged when
/// `needed <= current`, avoiding per-frame GPU buffer reallocations.
pub fn next_buffer_capacity(current: u64, needed: u64) -> u64 {
    let align = wgpu::COPY_BUFFER_ALIGNMENT;
    let aligned = needed.max(align).div_ceil(align) * align;
    if aligned <= current {
        current
    } else {
        aligned.max(current.saturating_mul(2))
    }
}

pub struct Mesh3dRenderer {
    pub screen_pipeline: wgpu::RenderPipeline,
    pub grab_pipeline: wgpu::RenderPipeline,
    pub uniform_buf: wgpu::Buffer,
    pub bind_group: wgpu::BindGroup,
    pub vbuf: wgpu::Buffer,
    pub ibuf: wgpu::Buffer,
    pub vbuf_cap: u64,
    pub ibuf_cap: u64,
    pub index_count: u32,
    pub depth_w: u32,
    pub depth_h: u32,
    pub depth_tex: Option<wgpu::Texture>,
    pub depth_view: Option<wgpu::TextureView>,
}

impl Mesh3dRenderer {
    pub fn new(device: &wgpu::Device, screen_format: wgpu::TextureFormat) -> Self {
        let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("mesh3d bgl"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            }],
        });
        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("mesh3d layout"),
            bind_group_layouts: &[&bgl],
            push_constant_ranges: &[],
        });
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("mesh3d shader"),
            source: wgpu::ShaderSource::Wgsl(MESH3D_WGSL.into()),
        });
        let vlayout = wgpu::VertexBufferLayout {
            array_stride: std::mem::size_of::<MeshVertex>() as wgpu::BufferAddress,
            step_mode: wgpu::VertexStepMode::Vertex,
            attributes: &[
                wgpu::VertexAttribute { offset: 0, shader_location: 0, format: wgpu::VertexFormat::Float32x3 },
                wgpu::VertexAttribute { offset: 12, shader_location: 1, format: wgpu::VertexFormat::Float32x3 },
                wgpu::VertexAttribute { offset: 24, shader_location: 2, format: wgpu::VertexFormat::Float32x3 },
            ],
        };
        let make_pipe = |fmt: wgpu::TextureFormat| {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some("mesh3d pipeline"),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: Some("vs_main"),
                    buffers: &[vlayout.clone()],
                    compilation_options: Default::default(),
                },
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: Some("fs_main"),
                    targets: &[Some(wgpu::ColorTargetState {
                        format: fmt,
                        blend: Some(wgpu::BlendState::REPLACE),
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                    compilation_options: Default::default(),
                }),
                primitive: wgpu::PrimitiveState {
                    topology: wgpu::PrimitiveTopology::TriangleList,
                    cull_mode: Some(wgpu::Face::Back),
                    ..Default::default()
                },
                depth_stencil: Some(wgpu::DepthStencilState {
                    format: wgpu::TextureFormat::Depth32Float,
                    depth_write_enabled: true,
                    depth_compare: wgpu::CompareFunction::Less,
                    stencil: wgpu::StencilState::default(),
                    bias: wgpu::DepthBiasState::default(),
                }),
                multisample: wgpu::MultisampleState::default(),
                multiview: None,
                cache: None,
            })
        };
        let uniform_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("mesh3d uniform"),
            size: std::mem::size_of::<MeshUniforms>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("mesh3d bg"),
            layout: &bgl,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: uniform_buf.as_entire_binding(),
            }],
        });

        let (verts, indices) = build_default_3d_scene();
        let vbuf_cap = next_buffer_capacity(0, (verts.len() * std::mem::size_of::<MeshVertex>()) as u64);
        let vbuf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("mesh3d vbuf"),
            size: vbuf_cap,
            usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: true,
        });
        {
            let bytes = bytemuck::cast_slice(&verts);
            vbuf.slice(..bytes.len() as u64)
                .get_mapped_range_mut()
                .copy_from_slice(bytes);
        }
        vbuf.unmap();

        let ibuf_cap = next_buffer_capacity(0, (indices.len() * std::mem::size_of::<u32>()) as u64);
        let ibuf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("mesh3d ibuf"),
            size: ibuf_cap,
            usage: wgpu::BufferUsages::INDEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: true,
        });
        {
            let bytes = bytemuck::cast_slice(&indices);
            ibuf.slice(..bytes.len() as u64)
                .get_mapped_range_mut()
                .copy_from_slice(bytes);
        }
        ibuf.unmap();

        Self {
            screen_pipeline: make_pipe(screen_format),
            grab_pipeline: make_pipe(wgpu::TextureFormat::Rgba8Unorm),
            uniform_buf,
            bind_group,
            vbuf,
            ibuf,
            vbuf_cap,
            ibuf_cap,
            index_count: indices.len() as u32,
            depth_w: 0,
            depth_h: 0,
            depth_tex: None,
            depth_view: None,
        }
    }

    /// Update vertex and index buffers in place via `queue.write_buffer`,
    /// reallocating GPU buffers only when byte capacity needs to grow.
    pub fn set_mesh(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        verts: &[MeshVertex],
        indices: &[u32],
    ) {
        if verts.is_empty() || indices.is_empty() {
            return;
        }
        let vbytes = bytemuck::cast_slice(verts);
        let vlen = vbytes.len() as u64;
        if vlen > self.vbuf_cap {
            let new_cap = next_buffer_capacity(self.vbuf_cap, vlen);
            self.vbuf = device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("mesh3d vbuf"),
                size: new_cap,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            self.vbuf_cap = new_cap;
        }
        queue.write_buffer(&self.vbuf, 0, vbytes);

        let ibytes = bytemuck::cast_slice(indices);
        let ilen = ibytes.len() as u64;
        if ilen > self.ibuf_cap {
            let new_cap = next_buffer_capacity(self.ibuf_cap, ilen);
            self.ibuf = device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("mesh3d ibuf"),
                size: new_cap,
                usage: wgpu::BufferUsages::INDEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            self.ibuf_cap = new_cap;
        }
        queue.write_buffer(&self.ibuf, 0, ibytes);
        self.index_count = indices.len() as u32;
    }

    pub fn ensure_depth(&mut self, device: &wgpu::Device, w: u32, h: u32) -> &wgpu::TextureView {
        let w = w.max(1);
        let h = h.max(1);
        if self.depth_w != w || self.depth_h != h || self.depth_view.is_none() {
            let tex = device.create_texture(&wgpu::TextureDescriptor {
                label: Some("mesh3d depth"),
                size: wgpu::Extent3d {
                    width: w,
                    height: h,
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Depth32Float,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
                view_formats: &[],
            });
            let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
            self.depth_w = w;
            self.depth_h = h;
            self.depth_tex = Some(tex);
            self.depth_view = Some(view);
        }
        self.depth_view.as_ref().unwrap()
    }

    pub fn render_into(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        enc: &mut wgpu::CommandEncoder,
        target_view: &wgpu::TextureView,
        w: u32,
        h: u32,
        yaw: f32,
        pitch: f32,
        zoom: f32,
        time: f32,
        use_grab_pipeline: bool,
    ) {
        let dist = 7.2 / zoom.clamp(0.35, 3.5);
        let ay = yaw + time * 0.45;
        let ap = (pitch + 0.45).clamp(0.12, 1.35);
        let eye = [
            dist * ap.cos() * ay.sin(),
            dist * ap.sin(),
            dist * ap.cos() * ay.cos(),
        ];
        let proj = mat4_perspective(45.0f32.to_radians(), (w.max(1) as f32) / (h.max(1) as f32), 0.1, 100.0);
        let view = mat4_look_at(eye, [0.0, 0.0, 0.0], [0.0, 1.0, 0.0]);
        let u = MeshUniforms {
            view_proj: mat4_mul(proj, view),
            model: mat4_trs([0.0, 0.0, 0.0], 0.0, 0.0, [1.0, 1.0, 1.0]),
            light_dir: [0.55, 0.85, 0.40, 0.0],
            cam_pos: [eye[0], eye[1], eye[2], 1.0],
        };
        queue.write_buffer(&self.uniform_buf, 0, bytemuck::bytes_of(&u));
        self.ensure_depth(device, w, h);
        let dview = self.depth_view.as_ref().unwrap();
        let pipe = if use_grab_pipeline {
            &self.grab_pipeline
        } else {
            &self.screen_pipeline
        };
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("mesh3d pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: target_view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: 0.04,
                        g: 0.06,
                        b: 0.11,
                        a: 1.0,
                    }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                view: dview,
                depth_ops: Some(wgpu::Operations {
                    load: wgpu::LoadOp::Clear(1.0),
                    store: wgpu::StoreOp::Store,
                }),
                stencil_ops: None,
            }),
            timestamp_writes: None,
            occlusion_query_set: None,
        });
        rp.set_pipeline(pipe);
        rp.set_bind_group(0, &self.bind_group, &[]);
        rp.set_vertex_buffer(0, self.vbuf.slice(..));
        rp.set_index_buffer(self.ibuf.slice(..), wgpu::IndexFormat::Uint32);
        rp.draw_indexed(0..self.index_count, 0, 0..1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    #[test]
    fn mesh_vertex_and_uniform_layouts() {
        assert_eq!(size_of::<MeshVertex>(), 36);
        assert_eq!(offset_of!(MeshVertex, pos), 0);
        assert_eq!(offset_of!(MeshVertex, normal), 12);
        assert_eq!(offset_of!(MeshVertex, color), 24);

        assert_eq!(size_of::<MeshUniforms>(), 160);
        assert_eq!(size_of::<MeshUniforms>() % 16, 0);
        assert_eq!(offset_of!(MeshUniforms, view_proj), 0);
        assert_eq!(offset_of!(MeshUniforms, model), 64);
        assert_eq!(offset_of!(MeshUniforms, light_dir), 128);
        assert_eq!(offset_of!(MeshUniforms, cam_pos), 144);
    }

    #[test]
    fn mesh3d_wgsl_parses_and_validates() {
        let module = wgpu::naga::front::wgsl::parse_str(MESH3D_WGSL)
            .expect("MESH3D_WGSL should parse cleanly");
        let mut validator = wgpu::naga::valid::Validator::new(
            wgpu::naga::valid::ValidationFlags::all(),
            wgpu::naga::valid::Capabilities::all(),
        );
        validator
            .validate(&module)
            .expect("MESH3D_WGSL should pass naga validation");
        let names: Vec<&str> = module.entry_points.iter().map(|e| e.name.as_str()).collect();
        assert!(names.contains(&"vs_main"));
        assert!(names.contains(&"fs_main"));
    }

    #[test]
    fn next_buffer_capacity_reuses_and_grows_geometrically() {
        assert_eq!(next_buffer_capacity(0, 100), 100);
        assert_eq!(next_buffer_capacity(0, 5), 8);
        assert_eq!(next_buffer_capacity(256, 128), 256);
        assert_eq!(next_buffer_capacity(256, 256), 256);
        assert_eq!(next_buffer_capacity(256, 260), 512);
        assert_eq!(next_buffer_capacity(256, 2048), 2048);
    }

    #[test]
    fn mat4_and_default_scene_invariants() {
        let id = mat4_trs([0.0, 0.0, 0.0], 0.0, 0.0, [1.0, 1.0, 1.0]);
        let t = mat4_trs([2.0, -3.0, 4.0], 0.0, 0.0, [1.0, 1.0, 1.0]);
        let prod = mat4_mul(id, t);
        assert_eq!(prod, t);
        assert_eq!(prod[3], [2.0, -3.0, 4.0, 1.0]);

        let p = mat4_perspective(45.0f32.to_radians(), 16.0 / 9.0, 0.1, 100.0);
        assert!(p[0][0] > 0.0 && p[1][1] > 0.0);
        assert_eq!(p[2][3], -1.0);

        let v = mat4_look_at([0.0, 0.0, 5.0], [0.0, 0.0, 0.0], [0.0, 1.0, 0.0]);
        assert!((v[3][2] + 5.0).abs() < 1e-5);

        let (verts, idx) = build_default_3d_scene();
        assert_eq!(verts.len(), 7 * 24);
        assert_eq!(idx.len(), 7 * 36);
        assert!(idx.iter().all(|&i| (i as usize) < verts.len()));
    }
}
