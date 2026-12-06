//! Hardware-instanced 2D Sprite Batch, GPU Texture Atlas manager, PNG loader,
//! and Post-FX pass (CRT scanlines / Bloom / Vignette) for `egfx-wgpu`.

use bytemuck::{Pod, Zeroable};
use std::collections::HashMap;
use std::fs::File;
use std::io::BufReader;

pub const MAX_SPRITES: usize = 16384;

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct SpriteInstance {
    pub pos_size: [f32; 4], // x, y, w, h (top-left in virtual world space)
    pub uv_rect: [f32; 4],  // u0, v0, u1, v1
    pub color: [f32; 4],    // r, g, b, a
    pub xform: [f32; 4],    // rotation_rad, 0, 0, 0
}

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct SpriteCameraUniform {
    pub screen_size: [f32; 2],  // physical viewport w, h
    pub virtual_size: [f32; 2], // logical virtual w, h
    pub cam_pos: [f32; 2],      // camera top-left world x, y
    pub cam_zoom: f32,
    pub _pad: f32,
}

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct PostFxUniform {
    pub resolution: [f32; 2],
    pub time: f32,
    pub mode: f32,     // 0=none, 1=crt, 2=bloom, 3=vignette
    pub strength: f32, // 0..1
    pub _pad: [f32; 3],
}

#[derive(Copy, Clone, Debug, PartialEq)]
pub struct DecodedSpriteFrame {
    pub clear_color: [f32; 3],
    pub cam_x: f32,
    pub cam_y: f32,
    pub cam_zoom: f32,
    pub virtual_w: f32,
    pub virtual_h: f32,
}

/// Pure headless decoder for the flat float array submitted from Elisp:
/// Header (8 floats): `[clear_r, clear_g, clear_b, cam_x, cam_y, cam_zoom, virtual_w, virtual_h]`
/// Each sprite (14 floats): `[tex_id, x, y, w, h, u0, v0, u1, v1, r, g, b, a, rot_rad]`
pub fn decode_sprite_frame<F>(
    data: &[f32],
    has_texture: F,
    instances: &mut Vec<SpriteInstance>,
    runs: &mut Vec<SpriteBatchRun>,
) -> Result<(DecodedSpriteFrame, usize), String>
where
    F: Fn(u32) -> bool,
{
    if data.len() < 8 {
        return Err("sprite-frame requires at least 8 header floats".to_string());
    }
    let header = DecodedSpriteFrame {
        clear_color: [data[0], data[1], data[2]],
        cam_x: data[3],
        cam_y: data[4],
        cam_zoom: if data[5] > 0.01 { data[5] } else { 1.0 },
        virtual_w: if data[6] > 1.0 { data[6] } else { 320.0 },
        virtual_h: if data[7] > 1.0 { data[7] } else { 180.0 },
    };

    instances.clear();
    runs.clear();
    let body = &data[8..];
    let count = (body.len() / 14).min(MAX_SPRITES);
    for i in 0..count {
        let s = &body[i * 14..(i + 1) * 14];
        let tex_id = s[0].max(0.0) as u32;
        let eff_tex = if has_texture(tex_id) { tex_id } else { 0 };
        instances.push(SpriteInstance {
            pos_size: [s[1], s[2], s[3], s[4]],
            uv_rect: [s[5], s[6], s[7], s[8]],
            color: [s[9], s[10], s[11], s[12]],
            xform: [s[13], 0.0, 0.0, 0.0],
        });
        if let Some(last) = runs.last_mut() {
            if last.tex_id == eff_tex {
                last.count += 1;
                continue;
            }
        }
        runs.push(SpriteBatchRun {
            tex_id: eff_tex,
            start: i as u32,
            count: 1,
        });
    }
    Ok((header, count))
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum PostFxMode {
    None,
    Crt,
    Bloom,
    Vignette,
}

impl PostFxMode {
    pub fn from_str(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "none" | "off" => Some(Self::None),
            "crt" => Some(Self::Crt),
            "bloom" => Some(Self::Bloom),
            "vignette" => Some(Self::Vignette),
            _ => None,
        }
    }

    pub fn as_f32(self) -> f32 {
        match self {
            Self::None => 0.0,
            Self::Crt => 1.0,
            Self::Bloom => 2.0,
            Self::Vignette => 3.0,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Crt => "crt",
            Self::Bloom => "bloom",
            Self::Vignette => "vignette",
        }
    }
}

pub struct GpuTextureEntry {
    pub _texture: wgpu::Texture,
    pub bind_group: wgpu::BindGroup,
    pub width: u32,
    pub height: u32,
}

pub struct SpriteBatchRun {
    pub tex_id: u32,
    pub start: u32,
    pub count: u32,
}

pub struct Sprite2dRenderer {
    pub cam_bgl: wgpu::BindGroupLayout,
    pub tex_bgl: wgpu::BindGroupLayout,
    pub screen_pipeline: wgpu::RenderPipeline,
    pub grab_pipeline: wgpu::RenderPipeline,
    pub cam_buf: wgpu::Buffer,
    pub cam_bg: wgpu::BindGroup,
    pub instance_buf: wgpu::Buffer,
    pub sampler_nearest: wgpu::Sampler,
    pub sampler_linear: wgpu::Sampler,
    pub textures: HashMap<u32, GpuTextureEntry>,
    pub next_tex_id: u32,

    // Active submitted frame data
    pub clear_color: [f32; 3],
    pub cam_x: f32,
    pub cam_y: f32,
    pub cam_zoom: f32,
    pub virtual_w: f32,
    pub virtual_h: f32,
    pub instances: Vec<SpriteInstance>,
    pub runs: Vec<SpriteBatchRun>,
}

const SPRITE2D_WGSL: &str = r#"
struct CamUniform {
    screen_size: vec2<f32>,
    virtual_size: vec2<f32>,
    cam_pos: vec2<f32>,
    cam_zoom: f32,
    _pad: f32,
};

@group(0) @binding(0) var<uniform> cam: CamUniform;
@group(1) @binding(0) var t_diffuse: texture_2d<f32>;
@group(1) @binding(1) var s_diffuse: sampler;

struct InstanceIn {
    @location(0) pos_size: vec4<f32>,
    @location(1) uv_rect: vec4<f32>,
    @location(2) color: vec4<f32>,
    @location(3) xform: vec4<f32>,
};

struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vid: u32, inst: InstanceIn) -> VsOut {
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(0.0, 0.0),
        vec2<f32>(1.0, 0.0),
        vec2<f32>(0.0, 1.0),
        vec2<f32>(1.0, 0.0),
        vec2<f32>(1.0, 1.0),
        vec2<f32>(0.0, 1.0),
    );
    let c = corners[vid];
    let size = inst.pos_size.zw;
    let center = inst.pos_size.xy + size * 0.5;
    let local = (c - vec2<f32>(0.5, 0.5)) * size;
    let rot = inst.xform.x;
    let cs = cos(rot);
    let sn = sin(rot);
    let rlocal = vec2<f32>(local.x * cs - local.y * sn, local.x * sn + local.y * cs);
    let world = center + rlocal;

    // Aspect-fit virtual viewport inside physical screen
    let v_w = max(cam.virtual_size.x, 1.0);
    let v_h = max(cam.virtual_size.y, 1.0);
    let s_w = max(cam.screen_size.x, 1.0);
    let s_h = max(cam.screen_size.y, 1.0);
    let fit_scale = min(s_w / v_w, s_h / v_h);
    let vp_w = v_w * fit_scale;
    let vp_h = v_h * fit_scale;
    let vp_x = (s_w - vp_w) * 0.5;
    let vp_y = (s_h - vp_h) * 0.5;

    let zoom = max(cam.cam_zoom, 0.01);
    let vx = (world.x - cam.cam_pos.x) * zoom;
    let vy = (world.y - cam.cam_pos.y) * zoom;
    let px = vp_x + vx * fit_scale;
    let py = vp_y + vy * fit_scale;

    let ndc_x = (px / s_w) * 2.0 - 1.0;
    let ndc_y = 1.0 - (py / s_h) * 2.0;

    var out: VsOut;
    out.pos = vec4<f32>(ndc_x, ndc_y, 0.0, 1.0);
    out.uv = mix(inst.uv_rect.xy, inst.uv_rect.zw, c);
    out.color = inst.color;
    return out;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let tex = textureSample(t_diffuse, s_diffuse, in.uv);
    let col = tex * in.color;
    if (col.a <= 0.004) {
        discard;
    }
    return vec4<f32>(col.rgb * col.a, col.a);
}
"#;

impl Sprite2dRenderer {
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue, screen_format: wgpu::TextureFormat) -> Self {
        let cam_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("sprite2d cam bgl"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            }],
        });

        let tex_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("sprite2d tex bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        multisampled: false,
                        view_dimension: wgpu::TextureViewDimension::D2,
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });

        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("sprite2d pipeline layout"),
            bind_group_layouts: &[&cam_bgl, &tex_bgl],
            push_constant_ranges: &[],
        });

        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("sprite2d shader"),
            source: wgpu::ShaderSource::Wgsl(SPRITE2D_WGSL.into()),
        });

        let inst_layout = wgpu::VertexBufferLayout {
            array_stride: std::mem::size_of::<SpriteInstance>() as wgpu::BufferAddress,
            step_mode: wgpu::VertexStepMode::Instance,
            attributes: &[
                wgpu::VertexAttribute {
                    offset: 0,
                    shader_location: 0,
                    format: wgpu::VertexFormat::Float32x4,
                },
                wgpu::VertexAttribute {
                    offset: 16,
                    shader_location: 1,
                    format: wgpu::VertexFormat::Float32x4,
                },
                wgpu::VertexAttribute {
                    offset: 32,
                    shader_location: 2,
                    format: wgpu::VertexFormat::Float32x4,
                },
                wgpu::VertexAttribute {
                    offset: 48,
                    shader_location: 3,
                    format: wgpu::VertexFormat::Float32x4,
                },
            ],
        };

        let make_pipe = |fmt: wgpu::TextureFormat| {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some("sprite2d pipeline"),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: Some("vs_main"),
                    buffers: &[inst_layout.clone()],
                    compilation_options: Default::default(),
                },
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: Some("fs_main"),
                    targets: &[Some(wgpu::ColorTargetState {
                        format: fmt,
                        blend: Some(wgpu::BlendState::PREMULTIPLIED_ALPHA_BLENDING),
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                    compilation_options: Default::default(),
                }),
                primitive: wgpu::PrimitiveState {
                    topology: wgpu::PrimitiveTopology::TriangleList,
                    ..Default::default()
                },
                depth_stencil: None,
                multisample: wgpu::MultisampleState::default(),
                multiview: None,
                cache: None,
            })
        };

        let screen_pipeline = make_pipe(screen_format);
        let grab_pipeline = make_pipe(wgpu::TextureFormat::Rgba8Unorm);

        let cam_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("sprite2d cam uniform"),
            size: std::mem::size_of::<SpriteCameraUniform>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let cam_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("sprite2d cam bg"),
            layout: &cam_bgl,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: cam_buf.as_entire_binding(),
            }],
        });

        let instance_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("sprite2d instances"),
            size: (MAX_SPRITES * std::mem::size_of::<SpriteInstance>()) as u64,
            usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        let sampler_nearest = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("sprite2d nearest"),
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Nearest,
            min_filter: wgpu::FilterMode::Nearest,
            mipmap_filter: wgpu::FilterMode::Nearest,
            ..Default::default()
        });
        let sampler_linear = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("sprite2d linear"),
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });

        let mut s = Self {
            cam_bgl,
            tex_bgl,
            screen_pipeline,
            grab_pipeline,
            cam_buf,
            cam_bg,
            instance_buf,
            sampler_nearest,
            sampler_linear,
            textures: HashMap::new(),
            next_tex_id: 1,
            clear_color: [0.06, 0.09, 0.16],
            cam_x: 0.0,
            cam_y: 0.0,
            cam_zoom: 1.0,
            virtual_w: 320.0,
            virtual_h: 180.0,
            instances: Vec::new(),
            runs: Vec::new(),
        };
        // Texture ID 0: built-in 1x1 solid white for untextured rectangles/HUD/particles.
        let white = [255u8, 255, 255, 255];
        let entry = s.create_texture_entry(device, queue, &white, 1, 1, false);
        s.textures.insert(0, entry);
        s
    }

    fn create_texture_entry(
        &self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        rgba: &[u8],
        w: u32,
        h: u32,
        linear: bool,
    ) -> GpuTextureEntry {
        let tex = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("sprite2d texture"),
            size: wgpu::Extent3d {
                width: w,
                height: h,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        queue.write_texture(
            wgpu::TexelCopyTextureInfo {
                texture: &tex,
                mip_level: 0,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            rgba,
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(w * 4),
                rows_per_image: Some(h),
            },
            wgpu::Extent3d {
                width: w,
                height: h,
                depth_or_array_layers: 1,
            },
        );
        let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
        let sampler = if linear {
            &self.sampler_linear
        } else {
            &self.sampler_nearest
        };
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("sprite2d tex bg"),
            layout: &self.tex_bgl,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(sampler),
                },
            ],
        });
        GpuTextureEntry {
            _texture: tex,
            bind_group,
            width: w,
            height: h,
        }
    }

    pub fn upload_rgba(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        rgba: &[u8],
        w: u32,
        h: u32,
        linear: bool,
    ) -> Result<u32, String> {
        if w == 0 || h == 0 || rgba.len() < (w as usize) * (h as usize) * 4 {
            return Err(format!(
                "Invalid RGBA texture payload ({} bytes for {}x{})",
                rgba.len(),
                w,
                h
            ));
        }
        let id = self.next_tex_id;
        self.next_tex_id = self.next_tex_id.saturating_add(1).max(1);
        let entry = self.create_texture_entry(device, queue, rgba, w, h, linear);
        self.textures.insert(id, entry);
        Ok(id)
    }

    pub fn load_png_file(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        path: &str,
        linear: bool,
    ) -> Result<(u32, u32, u32), String> {
        let file = File::open(path).map_err(|e| format!("Cannot open PNG '{path}': {e}"))?;
        let mut decoder = png::Decoder::new(BufReader::new(file));
        decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
        let mut reader = decoder
            .read_info()
            .map_err(|e| format!("PNG decode error '{path}': {e}"))?;
        let mut buf = vec![0u8; reader.output_buffer_size()];
        let info = reader
            .next_frame(&mut buf)
            .map_err(|e| format!("PNG frame error '{path}': {e}"))?;
        let bytes = &buf[..info.buffer_size()];
        let w = info.width;
        let h = info.height;
        let rgba: Vec<u8> = match info.color_type {
            png::ColorType::Rgba => bytes.to_vec(),
            png::ColorType::Rgb => {
                let mut out = Vec::with_capacity((w as usize) * (h as usize) * 4);
                for ch in bytes.chunks_exact(3) {
                    out.extend_from_slice(&[ch[0], ch[1], ch[2], 255]);
                }
                out
            }
            png::ColorType::GrayscaleAlpha => {
                let mut out = Vec::with_capacity((w as usize) * (h as usize) * 4);
                for ch in bytes.chunks_exact(2) {
                    out.extend_from_slice(&[ch[0], ch[0], ch[0], ch[1]]);
                }
                out
            }
            png::ColorType::Grayscale => {
                let mut out = Vec::with_capacity((w as usize) * (h as usize) * 4);
                for &g in bytes {
                    out.extend_from_slice(&[g, g, g, 255]);
                }
                out
            }
            other => {
                return Err(format!("Unsupported PNG color type: {other:?}"));
            }
        };
        let id = self.upload_rgba(device, queue, &rgba, w, h, linear)?;
        Ok((id, w, h))
    }

    pub fn destroy_texture(&mut self, tex_id: u32) -> bool {
        if tex_id == 0 {
            return false;
        }
        self.textures.remove(&tex_id).is_some()
    }

    /// Submit a flat float array from Elisp:
    /// Header (8 floats): [clear_r, clear_g, clear_b, cam_x, cam_y, cam_zoom, virtual_w, virtual_h]
    /// Each sprite (14 floats): [tex_id, x, y, w, h, u0, v0, u1, v1, r, g, b, a, rot_rad]
    pub fn submit_frame(&mut self, data: &[f32]) -> Result<usize, String> {
        let textures = &self.textures;
        let (header, count) = decode_sprite_frame(
            data,
            |id| textures.contains_key(&id),
            &mut self.instances,
            &mut self.runs,
        )?;
        self.clear_color = header.clear_color;
        self.cam_x = header.cam_x;
        self.cam_y = header.cam_y;
        self.cam_zoom = header.cam_zoom;
        self.virtual_w = header.virtual_w;
        self.virtual_h = header.virtual_h;
        Ok(count)
    }

    pub fn render_into(
        &self,
        queue: &wgpu::Queue,
        enc: &mut wgpu::CommandEncoder,
        target_view: &wgpu::TextureView,
        w: u32,
        h: u32,
        use_grab_pipeline: bool,
    ) {
        let cu = SpriteCameraUniform {
            screen_size: [w.max(1) as f32, h.max(1) as f32],
            virtual_size: [self.virtual_w, self.virtual_h],
            cam_pos: [self.cam_x, self.cam_y],
            cam_zoom: self.cam_zoom,
            _pad: 0.0,
        };
        queue.write_buffer(&self.cam_buf, 0, bytemuck::bytes_of(&cu));
        if !self.instances.is_empty() {
            queue.write_buffer(&self.instance_buf, 0, bytemuck::cast_slice(&self.instances));
        }
        let clear = wgpu::Color {
            r: self.clear_color[0] as f64,
            g: self.clear_color[1] as f64,
            b: self.clear_color[2] as f64,
            a: 1.0,
        };
        let pipe = if use_grab_pipeline {
            &self.grab_pipeline
        } else {
            &self.screen_pipeline
        };
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("sprite2d pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: target_view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(clear),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: None,
            timestamp_writes: None,
            occlusion_query_set: None,
        });
        if !self.runs.is_empty() {
            rp.set_pipeline(pipe);
            rp.set_bind_group(0, &self.cam_bg, &[]);
            rp.set_vertex_buffer(0, self.instance_buf.slice(..));
            for run in &self.runs {
                if let Some(tex) = self.textures.get(&run.tex_id) {
                    rp.set_bind_group(1, &tex.bind_group, &[]);
                    rp.draw(0..6, run.start..(run.start + run.count));
                }
            }
        }
    }
}

/* -------------------------------------------------------------------------
   Post-FX Blit Pipeline (CRT Scanlines / Bloom Glow / Vignette)
   ------------------------------------------------------------------------- */

const POSTFX_WGSL: &str = r#"
struct PostFxU {
    resolution: vec2<f32>,
    time: f32,
    mode: f32,
    strength: f32,
    _pad0: f32,
    _pad1: f32,
    _pad2: f32,
};

@group(0) @binding(0) var<uniform> u: PostFxU;
@group(0) @binding(1) var t_scene: texture_2d<f32>;
@group(0) @binding(2) var s_scene: sampler;

struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vid: u32) -> VsOut {
    var p = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0),
    );
    var out: VsOut;
    out.pos = vec4<f32>(p[vid], 0.0, 1.0);
    out.uv = vec2<f32>((p[vid].x + 1.0) * 0.5, (1.0 - p[vid].y) * 0.5);
    return out;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let str = clamp(u.strength, 0.0, 1.0);
    if (u.mode > 0.5 && u.mode < 1.5) {
        // CRT mode: subtle barrel curvature + scanlines + shadow mask + vignette
        let cc = in.uv * 2.0 - 1.0;
        let r2 = dot(cc, cc);
        let curved = cc * (1.0 + 0.045 * str * r2);
        let uv = curved * 0.5 + 0.5;
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return vec4<f32>(0.02, 0.02, 0.03, 1.0);
        }
        let ca = 0.0014 * str;
        let r = textureSample(t_scene, s_scene, uv + vec2<f32>(ca, 0.0)).r;
        let g = textureSample(t_scene, s_scene, uv).g;
        let b = textureSample(t_scene, s_scene, uv - vec2<f32>(ca, 0.0)).b;
        var col = vec3<f32>(r, g, b);
        let scan = 1.0 - (0.20 * str) * (0.5 + 0.5 * sin(uv.y * u.resolution.y * 1.5708));
        let vig = clamp(1.0 - 0.35 * str * r2, 0.45, 1.0);
        col = col * scan * vig * (1.0 + 0.10 * str);
        return vec4<f32>(col, 1.0);
    }
    if (u.mode >= 1.5 && u.mode < 2.5) {
        // Soft 5-tap Bloom glow
        let base = textureSample(t_scene, s_scene, in.uv).rgb;
        let px = (2.5 / max(u.resolution, vec2<f32>(1.0)));
        var acc = vec3<f32>(0.0);
        acc += max(textureSample(t_scene, s_scene, in.uv + vec2<f32>( px.x,  px.y)).rgb - 0.55, vec3<f32>(0.0));
        acc += max(textureSample(t_scene, s_scene, in.uv + vec2<f32>(-px.x,  px.y)).rgb - 0.55, vec3<f32>(0.0));
        acc += max(textureSample(t_scene, s_scene, in.uv + vec2<f32>( px.x, -px.y)).rgb - 0.55, vec3<f32>(0.0));
        acc += max(textureSample(t_scene, s_scene, in.uv + vec2<f32>(-px.x, -px.y)).rgb - 0.55, vec3<f32>(0.0));
        let col = min(base + acc * (0.55 * str), vec3<f32>(1.0));
        return vec4<f32>(col, 1.0);
    }
    if (u.mode >= 2.5) {
        let base = textureSample(t_scene, s_scene, in.uv).rgb;
        let cc = in.uv * 2.0 - 1.0;
        let vig = clamp(1.0 - 0.45 * str * dot(cc, cc), 0.35, 1.0);
        return vec4<f32>(base * vig, 1.0);
    }
    return textureSample(t_scene, s_scene, in.uv);
}
"#;

pub struct PostFxPass {
    pub bgl: wgpu::BindGroupLayout,
    pub screen_pipeline: wgpu::RenderPipeline,
    pub grab_pipeline: wgpu::RenderPipeline,
    pub uniform_buf: wgpu::Buffer,
    pub sampler: wgpu::Sampler,
    pub rt_w: u32,
    pub rt_h: u32,
    pub rt_tex: Option<wgpu::Texture>,
    pub rt_view: Option<wgpu::TextureView>,
    pub bind_group: Option<wgpu::BindGroup>,
}

impl PostFxPass {
    pub fn new(device: &wgpu::Device, screen_format: wgpu::TextureFormat) -> Self {
        let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("postfx bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: None,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        multisampled: false,
                        view_dimension: wgpu::TextureViewDimension::D2,
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 2,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });
        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("postfx layout"),
            bind_group_layouts: &[&bgl],
            push_constant_ranges: &[],
        });
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("postfx shader"),
            source: wgpu::ShaderSource::Wgsl(POSTFX_WGSL.into()),
        });
        let make_pipe = |fmt: wgpu::TextureFormat| {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some("postfx pipeline"),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: Some("vs_main"),
                    buffers: &[],
                    compilation_options: Default::default(),
                },
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: Some("fs_main"),
                    targets: &[Some(wgpu::ColorTargetState {
                        format: fmt,
                        blend: None,
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                    compilation_options: Default::default(),
                }),
                primitive: wgpu::PrimitiveState::default(),
                depth_stencil: None,
                multisample: wgpu::MultisampleState::default(),
                multiview: None,
                cache: None,
            })
        };
        let uniform_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("postfx uniform"),
            size: std::mem::size_of::<PostFxUniform>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("postfx sampler"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        Self {
            bgl,
            screen_pipeline: make_pipe(screen_format),
            grab_pipeline: make_pipe(wgpu::TextureFormat::Rgba8Unorm),
            uniform_buf,
            sampler,
            rt_w: 0,
            rt_h: 0,
            rt_tex: None,
            rt_view: None,
            bind_group: None,
        }
    }

    pub fn ensure_rt(&mut self, device: &wgpu::Device, w: u32, h: u32) -> &wgpu::TextureView {
        let w = w.max(1);
        let h = h.max(1);
        if self.rt_w != w || self.rt_h != h || self.rt_view.is_none() {
            let tex = device.create_texture(&wgpu::TextureDescriptor {
                label: Some("postfx offscreen rt"),
                size: wgpu::Extent3d {
                    width: w,
                    height: h,
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba8Unorm,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
                view_formats: &[],
            });
            let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
            let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("postfx bg"),
                layout: &self.bgl,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: self.uniform_buf.as_entire_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: wgpu::BindingResource::TextureView(&view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 2,
                        resource: wgpu::BindingResource::Sampler(&self.sampler),
                    },
                ],
            });
            self.rt_w = w;
            self.rt_h = h;
            self.rt_tex = Some(tex);
            self.rt_view = Some(view);
            self.bind_group = Some(bg);
        }
        self.rt_view.as_ref().unwrap()
    }

    pub fn apply(
        &self,
        queue: &wgpu::Queue,
        enc: &mut wgpu::CommandEncoder,
        dst_view: &wgpu::TextureView,
        w: u32,
        h: u32,
        time: f32,
        mode: PostFxMode,
        strength: f32,
        use_grab_pipeline: bool,
    ) {
        let Some(bg) = self.bind_group.as_ref() else {
            return;
        };
        let u = PostFxUniform {
            resolution: [w.max(1) as f32, h.max(1) as f32],
            time,
            mode: mode.as_f32(),
            strength,
            _pad: [0.0; 3],
        };
        queue.write_buffer(&self.uniform_buf, 0, bytemuck::bytes_of(&u));
        let pipe = if use_grab_pipeline {
            &self.grab_pipeline
        } else {
            &self.screen_pipeline
        };
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("postfx apply pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: dst_view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: None,
            timestamp_writes: None,
            occlusion_query_set: None,
        });
        rp.set_pipeline(pipe);
        rp.set_bind_group(0, bg, &[]);
        rp.draw(0..3, 0..1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    #[test]
    fn sprite_and_postfx_uniform_layouts() {
        assert_eq!(size_of::<SpriteInstance>(), 64);
        assert_eq!(offset_of!(SpriteInstance, pos_size), 0);
        assert_eq!(offset_of!(SpriteInstance, uv_rect), 16);
        assert_eq!(offset_of!(SpriteInstance, color), 32);
        assert_eq!(offset_of!(SpriteInstance, xform), 48);

        assert_eq!(size_of::<SpriteCameraUniform>(), 32);
        assert_eq!(size_of::<SpriteCameraUniform>() % 16, 0);
        assert_eq!(offset_of!(SpriteCameraUniform, screen_size), 0);
        assert_eq!(offset_of!(SpriteCameraUniform, virtual_size), 8);
        assert_eq!(offset_of!(SpriteCameraUniform, cam_pos), 16);
        assert_eq!(offset_of!(SpriteCameraUniform, cam_zoom), 24);

        assert_eq!(size_of::<PostFxUniform>(), 32);
        assert_eq!(size_of::<PostFxUniform>() % 16, 0);
        assert_eq!(offset_of!(PostFxUniform, resolution), 0);
        assert_eq!(offset_of!(PostFxUniform, time), 8);
        assert_eq!(offset_of!(PostFxUniform, mode), 12);
        assert_eq!(offset_of!(PostFxUniform, strength), 16);
    }

    #[test]
    fn sprite2d_and_postfx_wgsl_validate_with_naga() {
        for (label, src) in [("SPRITE2D_WGSL", SPRITE2D_WGSL), ("POSTFX_WGSL", POSTFX_WGSL)] {
            let module = wgpu::naga::front::wgsl::parse_str(src)
                .unwrap_or_else(|e| panic!("{label} parse failed: {}", e.emit_to_string(src)));
            let mut validator = wgpu::naga::valid::Validator::new(
                wgpu::naga::valid::ValidationFlags::all(),
                wgpu::naga::valid::Capabilities::all(),
            );
            validator
                .validate(&module)
                .unwrap_or_else(|e| panic!("{label} validation failed: {e}"));
            let names: Vec<&str> = module.entry_points.iter().map(|e| e.name.as_str()).collect();
            assert!(names.contains(&"vs_main"));
            assert!(names.contains(&"fs_main"));
        }
    }

    #[test]
    fn postfx_mode_parsing_and_codes() {
        assert_eq!(PostFxMode::from_str("none"), Some(PostFxMode::None));
        assert_eq!(PostFxMode::from_str(" OFF "), Some(PostFxMode::None));
        assert_eq!(PostFxMode::from_str("CRT"), Some(PostFxMode::Crt));
        assert_eq!(PostFxMode::from_str("bloom"), Some(PostFxMode::Bloom));
        assert_eq!(PostFxMode::from_str("vignette"), Some(PostFxMode::Vignette));
        assert_eq!(PostFxMode::from_str("blur"), None);
        assert_eq!(PostFxMode::None.as_f32(), 0.0);
        assert_eq!(PostFxMode::Crt.as_f32(), 1.0);
        assert_eq!(PostFxMode::Bloom.as_f32(), 2.0);
        assert_eq!(PostFxMode::Vignette.as_f32(), 3.0);
        assert_eq!(PostFxMode::Crt.as_str(), "crt");
    }

    #[test]
    fn decode_sprite_frame_empty_partial_and_clamping() {
        let mut instances = Vec::new();
        let mut runs = Vec::new();
        assert!(decode_sprite_frame(&[], |_| false, &mut instances, &mut runs).is_err());
        assert!(decode_sprite_frame(&[0.0; 7], |_| false, &mut instances, &mut runs).is_err());

        // Header-only with degenerate zoom/virtual sizes falls back to safe defaults.
        let header_only = [0.1, 0.2, 0.3, 12.0, -4.0, 0.0, 0.5, -10.0];
        let (hdr, cnt) =
            decode_sprite_frame(&header_only, |_| false, &mut instances, &mut runs).unwrap();
        assert_eq!(cnt, 0);
        assert!(instances.is_empty());
        assert!(runs.is_empty());
        assert_eq!(hdr.clear_color, [0.1, 0.2, 0.3]);
        assert_eq!(hdr.cam_x, 12.0);
        assert_eq!(hdr.cam_y, -4.0);
        assert_eq!(hdr.cam_zoom, 1.0);
        assert_eq!(hdr.virtual_w, 320.0);
        assert_eq!(hdr.virtual_h, 180.0);

        // Partial trailing sprite (8 header + 14 sprite + 6 trailing floats) decodes 1 safely.
        let mut partial = vec![0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 640.0, 360.0];
        partial.extend_from_slice(&[
            3.0, 10.0, 20.0, 32.0, 48.0, 0.25, 0.5, 0.75, 1.0, 0.9, 0.8, 0.7, 0.6, 1.57,
        ]);
        partial.extend_from_slice(&[99.0; 6]);
        let (hdr, cnt) =
            decode_sprite_frame(&partial, |id| id == 3, &mut instances, &mut runs).unwrap();
        assert_eq!(cnt, 1);
        assert_eq!(hdr.cam_zoom, 2.0);
        assert_eq!(hdr.virtual_w, 640.0);
        assert_eq!(hdr.virtual_h, 360.0);
        assert_eq!(instances.len(), 1);
        assert_eq!(instances[0].pos_size, [10.0, 20.0, 32.0, 48.0]);
        assert_eq!(instances[0].uv_rect, [0.25, 0.5, 0.75, 1.0]);
        assert_eq!(instances[0].color, [0.9, 0.8, 0.7, 0.6]);
        assert_eq!(instances[0].xform, [1.57, 0.0, 0.0, 0.0]);
        assert_eq!(runs.len(), 1);
        assert_eq!((runs[0].tex_id, runs[0].start, runs[0].count), (3, 0, 1));
    }

    #[test]
    fn decode_sprite_frame_multi_sprite_run_coalescing_and_fallback() {
        let mut data = vec![0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 320.0, 180.0];
        // Sprite 0: tex 2 (valid)
        data.extend_from_slice(&[2.0, 0.0, 0.0, 8.0, 8.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.0]);
        // Sprite 1: tex 2 (coalesces into run 0)
        data.extend_from_slice(&[2.0, 8.0, 0.0, 8.0, 8.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.5, 0.0, 1.0, 0.2]);
        // Sprite 2: unknown tex 99 -> falls back to tex 0
        data.extend_from_slice(&[99.0, 16.0, 0.0, 8.0, 8.0, 0.0, 0.0, 1.0, 1.0, 0.5, 0.5, 0.5, 1.0, 0.0]);
        // Sprite 3: negative tex -5 -> clamps to 0, coalesces with sprite 2!
        data.extend_from_slice(&[-5.0, 24.0, 0.0, 8.0, 8.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.5, 0.0]);
        // Sprite 4: tex 2 again -> starts a new run
        data.extend_from_slice(&[2.0, 32.0, 0.0, 8.0, 8.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.0]);

        let mut instances = Vec::new();
        let mut runs = Vec::new();
        let (_, cnt) =
            decode_sprite_frame(&data, |id| id == 2, &mut instances, &mut runs).unwrap();
        assert_eq!(cnt, 5);
        assert_eq!(instances.len(), 5);
        assert_eq!(runs.len(), 3);
        assert_eq!((runs[0].tex_id, runs[0].start, runs[0].count), (2, 0, 2));
        assert_eq!((runs[1].tex_id, runs[1].start, runs[1].count), (0, 2, 2));
        assert_eq!((runs[2].tex_id, runs[2].start, runs[2].count), (2, 4, 1));
    }

    #[test]
    fn decode_sprite_frame_caps_at_max_sprites() {
        let total = MAX_SPRITES + 8;
        let mut data = vec![0.0f32; 8 + total * 14];
        data[5] = 1.0;
        data[6] = 320.0;
        data[7] = 180.0;
        let mut instances = Vec::new();
        let mut runs = Vec::new();
        let (_, cnt) = decode_sprite_frame(&data, |_| true, &mut instances, &mut runs).unwrap();
        assert_eq!(cnt, MAX_SPRITES);
        assert_eq!(instances.len(), MAX_SPRITES);
        assert_eq!(runs.len(), 1);
        assert_eq!(runs[0].count as usize, MAX_SPRITES);
    }
}
