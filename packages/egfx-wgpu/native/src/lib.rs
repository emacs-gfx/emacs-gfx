//! `egfx-wgpu-core`: Zero-copy Rust `wgpu` 2.0 direct-GPU engine for `egfx` ABI v3.
//!
//! Provides:
//!   - Fullscreen hot-reloadable WGSL shader scenes (`crystal`, `nebula`, `terrain`)
//!   - Hardware-instanced 2D Sprite Batch (`sprite2d`) + GPU Texture Atlas & PNG loader
//!   - Depth-buffered 3D Lit Mesh pipeline (`mesh3d`) + custom mesh upload
//!   - Universal GPU Post-FX pass (`none`, `crt`, `bloom`, `vignette`)
//!   - Raw physical keyboard + native Gamepad event forwarding to Elisp
//!   - Reusable Rust modules (`abi`, `gpu`, `sprite2d`, `mesh3d`, `shaders`) for Bevy/3D hosts

pub mod abi;
pub mod gpu;
pub mod mesh3d;
pub mod shaders;
pub mod sprite2d;

use abi::*;
use gpu::*;
use mesh3d::*;
use shaders::*;
use sprite2d::*;

use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::{Arc, Mutex};

const EGFX_WGPU_NATIVE_VERSION: i32 = 2;

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum RenderMode {
    Shader,
    Sprite2d,
    Mesh3d,
}

impl RenderMode {
    fn as_str(self) -> &'static str {
        match self {
            Self::Shader => "shader",
            Self::Sprite2d => "sprite2d",
            Self::Mesh3d => "mesh3d",
        }
    }
}

struct WgpuState {
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    gpu: Arc<GpuShared>,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    configured: bool,
    screen_format: wgpu::TextureFormat,
    uniform_buf: wgpu::Buffer,
    bind_group: wgpu::BindGroup,
    program: CompiledProgram,
    preset_name: String,
    active_wgsl: String,

    // 2.0 Pipelines
    mode: RenderMode,
    sprite2d: Sprite2dRenderer,
    mesh3d: Mesh3dRenderer,
    postfx: PostFxPass,
    postfx_mode: PostFxMode,
    postfx_strength: f32,

    // Live simulation & interactive 3D camera state
    paused: bool,
    speed: f32,
    elapsed: f64,
    last_time: f64,
    frames: u64,
    fps_win_start: f64,
    fps_win_frames: u32,
    measured_fps: f64,
    needs_once: bool,

    // Orbit camera + pointer state
    cam_yaw: f32,
    cam_pitch: f32,
    cam_zoom: f32,
    dragging: bool,
    last_mx: f64,
    last_my: f64,
    mouse_down_xy: [f32; 2],
    mouse_xy: [f32; 2],
    params: [f32; 4],
}

unsafe impl Send for WgpuState {}

struct WgpuSurfaceCtx {
    inner: Mutex<WgpuState>,
}

unsafe fn host_request_redraw(host: *const EgfxHostApi, surf: *mut EgfxSurface) {
    if !host.is_null() && !surf.is_null() {
        if let Some(f) = (*host).request_redraw {
            f(surf);
        }
    }
}

struct StatsSnapshot {
    host: *const EgfxHostApi,
    surf: *mut EgfxSurface,
    fps: f64,
    frames: u64,
    paused: bool,
    width: u32,
    height: u32,
}

enum InputEmit {
    Key {
        code: u32,
        down: bool,
        repeat: bool,
        modifiers: u32,
    },
    GamepadBtn {
        pad: u32,
        code: u32,
        down: bool,
    },
    GamepadAxis {
        pad: u32,
        code: u32,
        value: f64,
    },
    Focus(bool),
}

unsafe fn host_emit_input(host: *const EgfxHostApi, surf: *mut EgfxSurface, ev: InputEmit) {
    if host.is_null() || surf.is_null() {
        return;
    }
    let Some(emit) = (*host).emit_event else {
        return;
    };
    match ev {
        InputEmit::Focus(gained) => {
            let name = if gained {
                b"focus-gained\0".as_ptr() as *const c_char
            } else {
                b"focus-lost\0".as_ptr() as *const c_char
            };
            emit(surf, name, std::ptr::null(), 0);
        }
        InputEmit::Key {
            code,
            down,
            repeat,
            modifiers,
        } => {
            let kvs = [
                EgfxKv {
                    key: b"code\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion { i: code as i64 },
                    },
                },
                EgfxKv {
                    key: b"down\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_BOOL,
                        owned: false,
                        as_val: EgfxValUnion { b: down },
                    },
                },
                EgfxKv {
                    key: b"repeat\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_BOOL,
                        owned: false,
                        as_val: EgfxValUnion { b: repeat },
                    },
                },
                EgfxKv {
                    key: b"modifiers\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion {
                            i: modifiers as i64,
                        },
                    },
                },
            ];
            emit(surf, b"key\0".as_ptr() as *const c_char, kvs.as_ptr(), kvs.len());
        }
        InputEmit::GamepadBtn { pad, code, down } => {
            let kvs = [
                EgfxKv {
                    key: b"pad\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion { i: pad as i64 },
                    },
                },
                EgfxKv {
                    key: b"code\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion { i: code as i64 },
                    },
                },
                EgfxKv {
                    key: b"down\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_BOOL,
                        owned: false,
                        as_val: EgfxValUnion { b: down },
                    },
                },
            ];
            emit(
                surf,
                b"gamepad-button\0".as_ptr() as *const c_char,
                kvs.as_ptr(),
                kvs.len(),
            );
        }
        InputEmit::GamepadAxis { pad, code, value } => {
            let kvs = [
                EgfxKv {
                    key: b"pad\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion { i: pad as i64 },
                    },
                },
                EgfxKv {
                    key: b"code\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_INT,
                        owned: false,
                        as_val: EgfxValUnion { i: code as i64 },
                    },
                },
                EgfxKv {
                    key: b"value\0".as_ptr() as *const c_char,
                    value: EgfxVal {
                        kind: EGFX_VAL_DOUBLE,
                        owned: false,
                        as_val: EgfxValUnion { d: value },
                    },
                },
            ];
            emit(
                surf,
                b"gamepad-axis\0".as_ptr() as *const c_char,
                kvs.as_ptr(),
                kvs.len(),
            );
        }
    }
}

unsafe fn host_emit_stats(s: &StatsSnapshot) {
    if s.host.is_null() || s.surf.is_null() {
        return;
    }
    let Some(emit) = (*s.host).emit_event else {
        return;
    };
    let kvs = [
        EgfxKv {
            key: b"fps\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_DOUBLE,
                owned: false,
                as_val: EgfxValUnion { d: s.fps },
            },
        },
        EgfxKv {
            key: b"frames\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: s.frames as i64 },
            },
        },
        EgfxKv {
            key: b"paused\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_BOOL,
                owned: false,
                as_val: EgfxValUnion { b: s.paused },
            },
        },
        EgfxKv {
            key: b"width\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: s.width as i64 },
            },
        },
        EgfxKv {
            key: b"height\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: s.height as i64 },
            },
        },
    ];
    emit(
        s.surf,
        b"stats\0".as_ptr() as *const c_char,
        kvs.as_ptr(),
        kvs.len(),
    );
}

impl WgpuState {
    fn now_sec(&self) -> f64 {
        unsafe {
            if let Some(f) = (*self.host).now_sec {
                f()
            } else {
                0.0
            }
        }
    }

    fn surface_clear_color(&self) -> wgpu::Color {
        let mut ss: EgfxSurfaceState = unsafe { std::mem::zeroed() };
        unsafe {
            if let Some(f) = (*self.host).get_surface_state {
                f(self.surf, &mut ss);
            }
        }
        let a = if ss.transparent { 0.0 } else { ss.bg_rgba[3] as f64 };
        wgpu::Color {
            r: (ss.bg_rgba[0] as f64) * a,
            g: (ss.bg_rgba[1] as f64) * a,
            b: (ss.bg_rgba[2] as f64) * a,
            a,
        }
    }

    fn ensure_configured(&mut self, w: u32, h: u32) {
        let w = w.max(1);
        let h = h.max(1);
        if !self.configured || self.config.width != w || self.config.height != h {
            self.config.width = w;
            self.config.height = h;
            self.surface.configure(&self.gpu.device, &self.config);
            self.configured = true;
        }
    }

    fn make_uniforms(&self, w: u32, h: u32, dt: f32) -> ShaderUniforms {
        ShaderUniforms {
            resolution: [w.max(1) as f32, h.max(1) as f32],
            time: self.elapsed as f32,
            dt,
            mouse: [
                self.mouse_xy[0],
                self.mouse_xy[1],
                if self.dragging { self.mouse_down_xy[0] } else { -1.0 },
                if self.dragging { self.mouse_down_xy[1] } else { -1.0 },
            ],
            camera: [self.cam_yaw, self.cam_pitch, self.cam_zoom, self.frames as f32],
            params: self.params,
        }
    }

    fn render_scene_into(
        &mut self,
        enc: &mut wgpu::CommandEncoder,
        target_view: &wgpu::TextureView,
        w: u32,
        h: u32,
        dt: f32,
        use_grab_pipeline: bool,
    ) {
        match self.mode {
            RenderMode::Sprite2d => {
                self.sprite2d
                    .render_into(&self.gpu.queue, enc, target_view, w, h, use_grab_pipeline);
            }
            RenderMode::Mesh3d => {
                self.mesh3d.render_into(
                    &self.gpu.device,
                    &self.gpu.queue,
                    enc,
                    target_view,
                    w,
                    h,
                    self.cam_yaw,
                    self.cam_pitch,
                    self.cam_zoom,
                    self.elapsed as f32,
                    use_grab_pipeline,
                );
            }
            RenderMode::Shader => {
                let uniforms = self.make_uniforms(w, h, dt);
                self.gpu
                    .queue
                    .write_buffer(&self.uniform_buf, 0, bytemuck::bytes_of(&uniforms));
                let clear = self.surface_clear_color();
                let pipe = if use_grab_pipeline {
                    &self.program.grab_pipeline
                } else {
                    &self.program.screen_pipeline
                };
                let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("egfx-wgpu shader pass"),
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
                rp.set_pipeline(pipe);
                rp.set_bind_group(0, &self.bind_group, &[]);
                rp.draw(0..3, 0..1);
            }
        }
    }

    fn encode_full_frame(
        &mut self,
        enc: &mut wgpu::CommandEncoder,
        final_view: &wgpu::TextureView,
        w: u32,
        h: u32,
        dt: f32,
        final_is_grab: bool,
    ) {
        if self.postfx_mode == PostFxMode::None {
            self.render_scene_into(enc, final_view, w, h, dt, final_is_grab);
        } else {
            self.postfx.ensure_rt(&self.gpu.device, w, h);
            // SAFETY: rt_view lives inside self.postfx and is unchanged during this encode.
            let rt_ptr: *const wgpu::TextureView = self.postfx.rt_view.as_ref().unwrap();
            unsafe {
                self.render_scene_into(enc, &*rt_ptr, w, h, dt, true);
            }
            self.postfx.apply(
                &self.gpu.queue,
                enc,
                final_view,
                w,
                h,
                self.elapsed as f32,
                self.postfx_mode,
                self.postfx_strength,
                final_is_grab,
            );
        }
    }
}

unsafe extern "C" fn wgpu_create(
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    _gpu_desc: *const EgfxGpuDesc,
    init_args: *const c_char,
) -> *mut c_void {
    if surf.is_null() || host.is_null() {
        return std::ptr::null_mut();
    }
    let Some(gpu) = get_shared_gpu() else {
        return std::ptr::null_mut();
    };
    let mut raw: EgfxRawWindowHandle = std::mem::zeroed();
    let Some(get_raw) = (*host).get_raw_handle else {
        return std::ptr::null_mut();
    };
    if !get_raw(surf, &mut raw) {
        return std::ptr::null_mut();
    }
    let Ok(surface) = create_surface_from_egfx(&gpu.instance, &raw) else {
        return std::ptr::null_mut();
    };

    let caps = surface.get_capabilities(&gpu.adapter);
    if caps.formats.is_empty() {
        return std::ptr::null_mut();
    }
    let screen_format = caps
        .formats
        .iter()
        .copied()
        .find(|f| *f == wgpu::TextureFormat::Bgra8Unorm)
        .or_else(|| {
            caps.formats
                .iter()
                .copied()
                .find(|f| *f == wgpu::TextureFormat::Rgba8Unorm)
        })
        .unwrap_or(caps.formats[0]);

    let alpha_mode = caps
        .alpha_modes
        .iter()
        .copied()
        .find(|m| *m == wgpu::CompositeAlphaMode::PreMultiplied)
        .or_else(|| {
            caps.alpha_modes
                .iter()
                .copied()
                .find(|m| *m == wgpu::CompositeAlphaMode::Opaque)
        })
        .unwrap_or(caps.alpha_modes[0]);

    /* Prefer non-blocking present modes so Emacs's main thread never stalls
       inside nextDrawable/present when paced externally at 60 Hz. */
    let present_mode = if caps.present_modes.contains(&wgpu::PresentMode::Mailbox) {
        wgpu::PresentMode::Mailbox
    } else if caps.present_modes.contains(&wgpu::PresentMode::Immediate) {
        wgpu::PresentMode::Immediate
    } else if caps.present_modes.contains(&wgpu::PresentMode::AutoNoVsync) {
        wgpu::PresentMode::AutoNoVsync
    } else if caps.present_modes.contains(&wgpu::PresentMode::Fifo) {
        wgpu::PresentMode::Fifo
    } else {
        wgpu::PresentMode::AutoVsync
    };

    let config = wgpu::SurfaceConfiguration {
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        format: screen_format,
        width: 1,
        height: 1,
        present_mode,
        desired_maximum_frame_latency: 2,
        alpha_mode,
        view_formats: vec![],
    };

    let preset_arg = if !init_args.is_null() {
        CStr::from_ptr(init_args).to_str().unwrap_or("crystal").trim()
    } else {
        "crystal"
    };

    let (mode, preset_name, src) = match preset_arg {
        "sprite2d" => (
            RenderMode::Sprite2d,
            "sprite2d".to_string(),
            SHADER_CRYSTAL.to_string(),
        ),
        "mesh3d" => (
            RenderMode::Mesh3d,
            "mesh3d".to_string(),
            SHADER_CRYSTAL.to_string(),
        ),
        other => {
            if let Some(p) = preset_source(other) {
                (
                    RenderMode::Shader,
                    if other.is_empty() { "crystal" } else { other }.to_string(),
                    p.to_string(),
                )
            } else {
                (
                    RenderMode::Shader,
                    "crystal".to_string(),
                    SHADER_CRYSTAL.to_string(),
                )
            }
        }
    };

    let Ok(program) = compile_wgsl_program(&gpu, &src, screen_format) else {
        return std::ptr::null_mut();
    };

    let uniform_buf = gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("egfx-wgpu uniforms"),
        size: std::mem::size_of::<ShaderUniforms>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let bind_group = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("egfx-wgpu bind group"),
        layout: &gpu.bind_group_layout,
        entries: &[wgpu::BindGroupEntry {
            binding: 0,
            resource: uniform_buf.as_entire_binding(),
        }],
    });

    let sprite2d = Sprite2dRenderer::new(&gpu.device, &gpu.queue, screen_format);
    let mesh3d = Mesh3dRenderer::new(&gpu.device, screen_format);
    let postfx = PostFxPass::new(&gpu.device, screen_format);

    let now = if let Some(f) = (*host).now_sec { f() } else { 0.0 };
    let ctx = Box::new(WgpuSurfaceCtx {
        inner: Mutex::new(WgpuState {
            surf,
            host,
            gpu,
            surface,
            config,
            configured: false,
            screen_format,
            uniform_buf,
            bind_group,
            program,
            preset_name,
            active_wgsl: src,
            mode,
            sprite2d,
            mesh3d,
            postfx,
            postfx_mode: PostFxMode::None,
            postfx_strength: 0.65,
            paused: false,
            speed: 1.0,
            elapsed: 0.0,
            last_time: now,
            frames: 0,
            fps_win_start: now,
            fps_win_frames: 0,
            measured_fps: 0.0,
            needs_once: true,
            cam_yaw: 0.35,
            cam_pitch: 0.08,
            cam_zoom: 1.0,
            dragging: false,
            last_mx: 0.0,
            last_my: 0.0,
            mouse_down_xy: [0.0, 0.0],
            mouse_xy: [0.0, 0.0],
            params: [0.5, 0.5, 0.5, 0.5],
        }),
    });
    Box::into_raw(ctx) as *mut c_void
}

unsafe extern "C" fn wgpu_resize(user: *mut c_void, phys_w: c_int, phys_h: c_int, _scale: f64) {
    if user.is_null() || phys_w <= 0 || phys_h <= 0 {
        return;
    }
    let ctx = &*(user as *const WgpuSurfaceCtx);
    if let Ok(mut st) = ctx.inner.lock() {
        st.ensure_configured(phys_w as u32, phys_h as u32);
        st.needs_once = true;
    }
}

unsafe extern "C" fn wgpu_needs_redraw(user: *mut c_void) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const WgpuSurfaceCtx);
    match ctx.inner.lock() {
        Ok(st) => {
            if st.mode == RenderMode::Sprite2d {
                st.needs_once
            } else {
                !st.paused || st.needs_once
            }
        }
        Err(_) => false,
    }
}

unsafe extern "C" fn wgpu_render(
    user: *mut c_void,
    phys_w: c_int,
    phys_h: c_int,
    visible: bool,
) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const WgpuSurfaceCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return false;
    };
    let now = st.now_sec();
    if !visible || phys_w <= 0 || phys_h <= 0 {
        st.last_time = now;
        return true;
    }

    let dt = ((now - st.last_time).clamp(0.0, 0.1)) as f32;
    st.last_time = now;
    if !st.paused {
        st.elapsed += (dt as f64) * (st.speed as f64);
    }
    st.needs_once = false;

    st.ensure_configured(phys_w as u32, phys_h as u32);
    let frame = match st.surface.get_current_texture() {
        Ok(f) => f,
        Err(wgpu::SurfaceError::Outdated | wgpu::SurfaceError::Lost) => {
            st.configured = false;
            st.ensure_configured(phys_w as u32, phys_h as u32);
            match st.surface.get_current_texture() {
                Ok(f) => f,
                Err(_) => return false,
            }
        }
        Err(_) => return false,
    };

    let view = frame
        .texture
        .create_view(&wgpu::TextureViewDescriptor::default());
    let mut enc = st
        .gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("egfx-wgpu render"),
        });
    st.encode_full_frame(&mut enc, &view, phys_w as u32, phys_h as u32, dt, false);
    st.gpu.queue.submit(Some(enc.finish()));
    frame.present();

    st.frames += 1;
    st.fps_win_frames += 1;
    let win_dt = now - st.fps_win_start;
    let emit_snap = if win_dt >= 0.5 {
        st.measured_fps = (st.fps_win_frames as f64) / win_dt;
        st.fps_win_start = now;
        st.fps_win_frames = 0;
        Some(StatsSnapshot {
            host: st.host,
            surf: st.surf,
            fps: st.measured_fps,
            frames: st.frames,
            paused: st.paused,
            width: st.config.width,
            height: st.config.height,
        })
    } else {
        None
    };
    drop(st);
    if let Some(snap) = emit_snap {
        host_emit_stats(&snap);
    }
    true
}

unsafe extern "C" fn wgpu_grab_rgba(
    user: *mut c_void,
    w: c_int,
    h: c_int,
    dst_rgba: *mut u8,
) -> bool {
    if user.is_null() || dst_rgba.is_null() || w <= 0 || h <= 0 {
        return false;
    }
    let ctx = &*(user as *const WgpuSurfaceCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return false;
    };
    let uw = w as u32;
    let uh = h as u32;
    let tex = st.gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("egfx-wgpu grab rt"),
        size: wgpu::Extent3d {
            width: uw,
            height: uh,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let view = tex.create_view(&wgpu::TextureViewDescriptor::default());

    let unpadded_bpr = uw * 4;
    let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
    let padded_bpr = ((unpadded_bpr + align - 1) / align) * align;
    let buf_size = (padded_bpr as u64) * (uh as u64);
    let staging = st.gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("egfx-wgpu grab staging"),
        size: buf_size,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let mut enc = st
        .gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("egfx-wgpu grab encoder"),
        });
    st.encode_full_frame(&mut enc, &view, uw, uh, 0.016, true);
    enc.copy_texture_to_buffer(
        wgpu::TexelCopyTextureInfo {
            texture: &tex,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        wgpu::TexelCopyBufferInfo {
            buffer: &staging,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(padded_bpr),
                rows_per_image: Some(uh),
            },
        },
        wgpu::Extent3d {
            width: uw,
            height: uh,
            depth_or_array_layers: 1,
        },
    );
    st.gpu.queue.submit(Some(enc.finish()));

    let slice = staging.slice(..);
    let (tx, rx) = std::sync::mpsc::channel();
    slice.map_async(wgpu::MapMode::Read, move |res| {
        let _ = tx.send(res);
    });
    st.gpu.device.poll(wgpu::Maintain::Wait);
    if !matches!(rx.recv(), Ok(Ok(()))) {
        return false;
    }
    let dst = std::slice::from_raw_parts_mut(dst_rgba, (uw as usize) * (uh as usize) * 4);
    let mapped = slice.get_mapped_range();
    let row_bytes = unpadded_bpr as usize;
    let pitch = padded_bpr as usize;
    for y in 0..(uh as usize) {
        let src_off = y * pitch;
        let dst_off = y * row_bytes;
        dst[dst_off..dst_off + row_bytes].copy_from_slice(&mapped[src_off..src_off + row_bytes]);
    }
    drop(mapped);
    staging.unmap();
    true
}

unsafe extern "C" fn wgpu_on_input(user: *mut c_void, ev: *const EgfxInputEvent) {
    if user.is_null() || ev.is_null() {
        return;
    }
    let ev = &*ev;
    let ctx = &*(user as *const WgpuSurfaceCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return;
    };
    let host = st.host;
    let surf = st.surf;
    let mut dirty = false;
    let mut emit_ev: Option<InputEmit> = None;

    match ev.ev_type {
        EGFX_EV_POINTER_DOWN => {
            if ev.code == 1 {
                st.dragging = true;
                st.last_mx = ev.x;
                st.last_my = ev.y;
                st.mouse_down_xy = [ev.x as f32, ev.y as f32];
                st.mouse_xy = [ev.x as f32, ev.y as f32];
                dirty = true;
            }
        }
        EGFX_EV_POINTER_UP | EGFX_EV_POINTER_LEAVE => {
            if st.dragging {
                st.dragging = false;
                dirty = true;
            }
        }
        EGFX_EV_FOCUS_IN => {
            emit_ev = Some(InputEmit::Focus(true));
        }
        EGFX_EV_FOCUS_OUT => {
            if st.dragging {
                st.dragging = false;
                dirty = true;
            }
            emit_ev = Some(InputEmit::Focus(false));
        }
        EGFX_EV_POINTER_MOVE => {
            st.mouse_xy = [ev.x as f32, ev.y as f32];
            if st.dragging && st.mode != RenderMode::Sprite2d {
                let dx = (ev.x - st.last_mx) as f32;
                let dy = (ev.y - st.last_my) as f32;
                st.last_mx = ev.x;
                st.last_my = ev.y;
                st.cam_yaw += dx * 0.008;
                st.cam_pitch = (st.cam_pitch + dy * 0.006).clamp(-0.6, 1.1);
                dirty = true;
            }
        }
        EGFX_EV_WHEEL => {
            if st.mode != RenderMode::Sprite2d {
                let delta = (ev.dy as f32).clamp(-10.0, 10.0);
                st.cam_zoom = (st.cam_zoom * (delta * 0.04).exp()).clamp(0.4, 3.0);
                dirty = true;
            }
        }
        EGFX_EV_PINCH => {
            if st.mode != RenderMode::Sprite2d {
                let factor = 1.0 + (ev.dy as f32).clamp(-0.5, 0.5);
                st.cam_zoom = (st.cam_zoom * factor).clamp(0.4, 3.0);
                dirty = true;
            }
        }
        EGFX_EV_KEY_DOWN | EGFX_EV_KEY_UP => {
            emit_ev = Some(InputEmit::Key {
                code: ev.code,
                down: ev.ev_type == EGFX_EV_KEY_DOWN,
                repeat: ev.clicks != 0,
                modifiers: ev.modifiers,
            });
        }
        EGFX_EV_GAMEPAD_BUTTON_DOWN | EGFX_EV_GAMEPAD_BUTTON_UP => {
            emit_ev = Some(InputEmit::GamepadBtn {
                pad: ev.clicks,
                code: ev.code,
                down: ev.ev_type == EGFX_EV_GAMEPAD_BUTTON_DOWN,
            });
        }
        EGFX_EV_GAMEPAD_AXIS => {
            emit_ev = Some(InputEmit::GamepadAxis {
                pad: ev.clicks,
                code: ev.code,
                value: ev.x,
            });
        }
        _ => {}
    }

    let redraw_target = if dirty {
        st.needs_once = true;
        if st.paused {
            Some((host, surf))
        } else {
            None
        }
    } else {
        None
    };
    drop(st);
    if let Some(ie) = emit_ev {
        host_emit_input(host, surf, ie);
    }
    if let Some((h, s)) = redraw_target {
        host_request_redraw(h, s);
    }
}

unsafe extern "C" fn wgpu_call(
    user: *mut c_void,
    method: *const c_char,
    args: *const EgfxVal,
    nargs: usize,
    out: *mut EgfxVal,
    err_buf: *mut c_char,
    err_cap: usize,
) -> bool {
    if user.is_null() || method.is_null() || out.is_null() {
        return false;
    }
    let m = match CStr::from_ptr(method).to_str() {
        Ok(s) => s,
        Err(_) => return false,
    };
    let ctx = &*(user as *const WgpuSurfaceCtx);

    if m == "set-shader" || m == "set-preset" {
        if m == "set-preset" {
            if let Some(name) = arg_as_str(args, nargs, 0) {
                if name == "sprite2d" || name == "mesh3d" {
                    let (host, surf) = {
                        let Ok(mut st) = ctx.inner.lock() else {
                            write_err(err_buf, err_cap, "wgpu mutex poisoned");
                            return false;
                        };
                        st.mode = if name == "sprite2d" {
                            RenderMode::Sprite2d
                        } else {
                            RenderMode::Mesh3d
                        };
                        st.preset_name = name.to_string();
                        st.needs_once = true;
                        (st.host, st.surf)
                    };
                    host_request_redraw(host, surf);
                    (*out).kind = EGFX_VAL_BOOL;
                    (*out).as_val = EgfxValUnion { b: true };
                    return true;
                }
            }
        }

        let (preset_label, src_owned): (String, String) = if m == "set-shader" {
            let Some(src) = arg_as_str(args, nargs, 0) else {
                write_err(err_buf, err_cap, "set-shader requires WGSL source string");
                return false;
            };
            ("custom".to_string(), src.to_string())
        } else {
            let Some(name) = arg_as_str(args, nargs, 0) else {
                write_err(err_buf, err_cap, "set-preset requires preset name");
                return false;
            };
            let Some(src) = preset_source(name) else {
                write_err(
                    err_buf,
                    err_cap,
                    &format!("Unknown preset '{name}' (valid: crystal, nebula, terrain, mesh3d, sprite2d)"),
                );
                return false;
            };
            (name.to_string(), src.to_string())
        };

        let (gpu, screen_format) = {
            let Ok(st) = ctx.inner.lock() else {
                write_err(err_buf, err_cap, "wgpu mutex poisoned");
                return false;
            };
            (Arc::clone(&st.gpu), st.screen_format)
        };

        match compile_wgsl_program(&gpu, &src_owned, screen_format) {
            Ok(prog) => {
                let (host, surf) = {
                    let Ok(mut st) = ctx.inner.lock() else {
                        write_err(err_buf, err_cap, "wgpu mutex poisoned");
                        return false;
                    };
                    st.program = prog;
                    st.mode = RenderMode::Shader;
                    st.preset_name = preset_label;
                    st.active_wgsl = src_owned;
                    st.needs_once = true;
                    (st.host, st.surf)
                };
                host_request_redraw(host, surf);
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                return true;
            }
            Err(msg) => {
                write_err(err_buf, err_cap, &msg);
                return false;
            }
        }
    }

    let mut redraw_target: Option<(*const EgfxHostApi, *mut EgfxSurface)> = None;
    let ok = {
        let Ok(mut st) = ctx.inner.lock() else {
            write_err(err_buf, err_cap, "wgpu mutex poisoned");
            return false;
        };

        match m {
            "load-texture" => {
                let Some(path) = arg_as_str(args, nargs, 0) else {
                    write_err(err_buf, err_cap, "load-texture requires PNG file path");
                    return false;
                };
                let linear = arg_as_str(args, nargs, 1)
                    .map(|s| s.eq_ignore_ascii_case("linear"))
                    .unwrap_or(false);
                let gpu = Arc::clone(&st.gpu);
                match st.sprite2d.load_png_file(&gpu.device, &gpu.queue, path, linear) {
                    Ok((id, w, h)) => {
                        write_owned_string(&mut *out, &format!("{id}:{w}:{h}"));
                        true
                    }
                    Err(e) => {
                        write_err(err_buf, err_cap, &e);
                        false
                    }
                }
            }
            "upload-texture" => {
                let Some(bytes) = arg_as_bytes(args, nargs, 0) else {
                    write_err(err_buf, err_cap, "upload-texture requires RGBA byte string");
                    return false;
                };
                let w = arg_as_f64(args, nargs, 1).unwrap_or(0.0) as u32;
                let h = arg_as_f64(args, nargs, 2).unwrap_or(0.0) as u32;
                let linear = arg_as_str(args, nargs, 3)
                    .map(|s| s.eq_ignore_ascii_case("linear"))
                    .unwrap_or(false);
                let gpu = Arc::clone(&st.gpu);
                match st.sprite2d.upload_rgba(&gpu.device, &gpu.queue, bytes, w, h, linear) {
                    Ok(id) => {
                        write_owned_string(&mut *out, &format!("{id}:{w}:{h}"));
                        true
                    }
                    Err(e) => {
                        write_err(err_buf, err_cap, &e);
                        false
                    }
                }
            }
            "destroy-texture" => {
                let id = arg_as_f64(args, nargs, 0).unwrap_or(0.0) as u32;
                let removed = st.sprite2d.destroy_texture(id);
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: removed };
                true
            }
            "sprite-frame" => {
                let Some(floats) = arg_as_f32_slice(args, nargs, 0) else {
                    write_err(err_buf, err_cap, "sprite-frame requires float vector");
                    return false;
                };
                let slice = if let Some(cnt_f) = arg_as_f64(args, nargs, 1) {
                    let want = 8usize.saturating_add((cnt_f.max(0.0) as usize).saturating_mul(14));
                    &floats[..want.min(floats.len())]
                } else {
                    floats
                };
                match st.sprite2d.submit_frame(slice) {
                    Ok(cnt) => {
                        st.mode = RenderMode::Sprite2d;
                        st.preset_name = "sprite2d".to_string();
                        st.needs_once = true;
                        redraw_target = Some((st.host, st.surf));
                        (*out).kind = EGFX_VAL_INT;
                        (*out).as_val = EgfxValUnion { i: cnt as i64 };
                        true
                    }
                    Err(e) => {
                        write_err(err_buf, err_cap, &e);
                        false
                    }
                }
            }
            "set-mesh" => {
                let Some(vf) = arg_as_f32_slice(args, nargs, 0) else {
                    write_err(err_buf, err_cap, "set-mesh requires vertex float vector (9 floats/vert)");
                    return false;
                };
                let Some(idx_f) = arg_as_f32_slice(args, nargs, 1) else {
                    write_err(err_buf, err_cap, "set-mesh requires index float vector");
                    return false;
                };
                if vf.len() < 9 || idx_f.len() < 3 {
                    write_err(err_buf, err_cap, "set-mesh requires >= 1 vertex and >= 3 indices");
                    return false;
                }
                let mut verts = Vec::with_capacity(vf.len() / 9);
                for ch in vf.chunks_exact(9) {
                    verts.push(MeshVertex {
                        pos: [ch[0], ch[1], ch[2]],
                        normal: [ch[3], ch[4], ch[5]],
                        color: [ch[6], ch[7], ch[8]],
                    });
                }
                let indices: Vec<u32> = idx_f.iter().map(|&x| x.max(0.0) as u32).collect();
                let gpu = Arc::clone(&st.gpu);
                st.mesh3d.set_mesh(&gpu.device, &verts, &indices);
                st.mode = RenderMode::Mesh3d;
                st.preset_name = "mesh3d".to_string();
                st.needs_once = true;
                redraw_target = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_INT;
                (*out).as_val = EgfxValUnion {
                    i: (indices.len() / 3) as i64,
                };
                true
            }
            "set-postfx" => {
                let Some(mode_s) = arg_as_str(args, nargs, 0) else {
                    write_err(err_buf, err_cap, "set-postfx requires mode (none/crt/bloom/vignette)");
                    return false;
                };
                let Some(pm) = PostFxMode::from_str(mode_s) else {
                    write_err(err_buf, err_cap, "Invalid postfx mode (valid: none, crt, bloom, vignette)");
                    return false;
                };
                st.postfx_mode = pm;
                if let Some(str_val) = arg_as_f64(args, nargs, 1) {
                    st.postfx_strength = (str_val as f32).clamp(0.0, 1.0);
                }
                st.needs_once = true;
                redraw_target = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "get-shader" => {
                write_owned_string(&mut *out, &st.active_wgsl);
                true
            }
            "set-paused" => {
                let next = arg_as_bool(args, nargs, 0).unwrap_or(!st.paused);
                st.paused = next;
                st.last_time = st.now_sec();
                st.needs_once = true;
                redraw_target = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: next };
                true
            }
            "set-speed" => {
                let sp = arg_as_f64(args, nargs, 0).unwrap_or(1.0).clamp(0.0, 8.0) as f32;
                st.speed = sp;
                (*out).kind = EGFX_VAL_DOUBLE;
                (*out).as_val = EgfxValUnion { d: sp as f64 };
                true
            }
            "set-params" => {
                for i in 0..4 {
                    if let Some(v) = arg_as_f64(args, nargs, i) {
                        st.params[i] = v as f32;
                    }
                }
                st.needs_once = true;
                redraw_target = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "reset-camera" => {
                st.cam_yaw = 0.35;
                st.cam_pitch = 0.08;
                st.cam_zoom = 1.0;
                st.needs_once = true;
                redraw_target = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "stats" => {
                let info = &st.gpu.adapter_info;
                let text = format!(
                    "adapter={}\nbackend={:?}\ndevice_type={:?}\nformat={:?}\nmode={}\npostfx={}\npreset={}\nfps={:.1}\nframes={}\npaused={}\nspeed={:.2}\nwidth={}\nheight={}\nsprites={}\ntextures={}\n",
                    info.name,
                    info.backend,
                    info.device_type,
                    st.screen_format,
                    st.mode.as_str(),
                    st.postfx_mode.as_str(),
                    st.preset_name,
                    st.measured_fps,
                    st.frames,
                    if st.paused { 1 } else { 0 },
                    st.speed,
                    st.config.width,
                    st.config.height,
                    st.sprite2d.instances.len(),
                    st.sprite2d.textures.len()
                );
                write_owned_string(&mut *out, &text);
                true
            }
            _ => {
                write_err(err_buf, err_cap, &format!("Unknown egfx-wgpu method: {m}"));
                false
            }
        }
    };
    if let Some((host, surf)) = redraw_target {
        host_request_redraw(host, surf);
    }
    ok
}

unsafe extern "C" fn wgpu_destroy(user: *mut c_void) {
    if user.is_null() {
        return;
    }
    let _ = Box::from_raw(user as *mut WgpuSurfaceCtx);
}

static WGPU_VTABLE: EgfxProviderVtable = EgfxProviderVtable {
    abi_version: EGFX_ABI_VERSION,
    name: b"egfx-wgpu\0".as_ptr() as *const c_char,
    create: Some(wgpu_create),
    resize: Some(wgpu_resize),
    render: Some(wgpu_render),
    grab_rgba: Some(wgpu_grab_rgba),
    on_input: Some(wgpu_on_input),
    destroy: Some(wgpu_destroy),
    needs_redraw: Some(wgpu_needs_redraw),
    call: Some(wgpu_call),
};

#[no_mangle]
pub extern "C" fn egfx_wgpu_native_version() -> i32 {
    EGFX_WGPU_NATIVE_VERSION
}

#[no_mangle]
pub extern "C" fn egfx_wgpu_native_available() -> bool {
    get_shared_gpu().is_some()
}

#[no_mangle]
pub unsafe extern "C" fn egfx_wgpu_adapter_info_text(buf: *mut c_char, cap: usize) -> usize {
    if buf.is_null() || cap == 0 {
        return 0;
    }
    let Some(gpu) = get_shared_gpu() else {
        return 0;
    };
    let info = &gpu.adapter_info;
    let text = format!(
        "name={}\nbackend={:?}\ndevice_type={:?}\ndriver={}\ndriver_info={}\n",
        info.name, info.backend, info.device_type, info.driver, info.driver_info
    );
    let bytes = text.as_bytes();
    let n = bytes.len().min(cap - 1);
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, n);
    *(buf as *mut u8).add(n) = 0;
    n
}

#[no_mangle]
pub unsafe extern "C" fn egfx_wgpu_register_egfx(host: *const EgfxHostApi) -> bool {
    if host.is_null() || (*host).abi_version != EGFX_ABI_VERSION {
        return false;
    }
    if let Some(reg) = (*host).register_provider {
        reg(&WGPU_VTABLE)
    } else {
        false
    }
}
