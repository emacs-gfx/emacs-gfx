//! `egfx-wgpu-core`: Zero-copy Rust `wgpu` direct-GPU provider for `egfx` ABI v3.
//!
//! Exports C entrypoints consumed by `csrc/emacs_entry.c` as well as Rust
//! modules (`abi`, `gpu`, `shaders`) reusable by downstream Rust games/engines.

pub mod abi;
pub mod gpu;
pub mod shaders;

use abi::*;
use gpu::*;
use shaders::*;

use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::{Arc, Mutex};

const EGFX_WGPU_NATIVE_VERSION: i32 = 1;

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

// Surface callbacks are always serialized by `egfx` on the active GPU presentation
// thread or under our per-surface mutex.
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

unsafe fn host_emit_stats(s: &StatsSnapshot) {
    if s.host.is_null() || s.surf.is_null() {
        return;
    }
    let Some(emit) = (*s.host).emit_event else {
        return;
    };
    let k_fps = b"fps\0".as_ptr() as *const c_char;
    let k_frames = b"frames\0".as_ptr() as *const c_char;
    let k_paused = b"paused\0".as_ptr() as *const c_char;
    let k_width = b"width\0".as_ptr() as *const c_char;
    let k_height = b"height\0".as_ptr() as *const c_char;
    let kvs = [
        EgfxKv {
            key: k_fps,
            value: EgfxVal {
                kind: EGFX_VAL_DOUBLE,
                owned: false,
                as_val: EgfxValUnion { d: s.fps },
            },
        },
        EgfxKv {
            key: k_frames,
            value: EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: s.frames as i64 },
            },
        },
        EgfxKv {
            key: k_paused,
            value: EgfxVal {
                kind: EGFX_VAL_BOOL,
                owned: false,
                as_val: EgfxValUnion { b: s.paused },
            },
        },
        EgfxKv {
            key: k_width,
            value: EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: s.width as i64 },
            },
        },
        EgfxKv {
            key: k_height,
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
    // Prefer non-sRGB Bgra8Unorm so WGSL gamma matches offscreen Rgba8Unorm grab.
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

    let present_mode = if caps.present_modes.contains(&wgpu::PresentMode::Fifo) {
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
    let (preset_name, src) = if let Some(p) = preset_source(preset_arg) {
        (
            if preset_arg.is_empty() { "crystal" } else { preset_arg }.to_string(),
            p.to_string(),
        )
    } else {
        ("crystal".to_string(), SHADER_CRYSTAL.to_string())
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
        Ok(st) => !st.paused || st.needs_once,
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

    let uniforms = st.make_uniforms(phys_w as u32, phys_h as u32, dt);
    st.gpu
        .queue
        .write_buffer(&st.uniform_buf, 0, bytemuck::bytes_of(&uniforms));

    let view = frame
        .texture
        .create_view(&wgpu::TextureViewDescriptor::default());
    let clear = st.surface_clear_color();
    let mut enc = st
        .gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("egfx-wgpu render"),
        });
    {
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("egfx-wgpu main pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &view,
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
        rp.set_pipeline(&st.program.screen_pipeline);
        rp.set_bind_group(0, &st.bind_group, &[]);
        rp.draw(0..3, 0..1);
    }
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
    // Returning `true' tells egfx L0 we presented directly to the native GPU swapchain.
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
    let Ok(st) = ctx.inner.lock() else {
        return false;
    };
    let uniforms = st.make_uniforms(w as u32, h as u32, 0.016);
    st.gpu
        .queue
        .write_buffer(&st.uniform_buf, 0, bytemuck::bytes_of(&uniforms));
    let clear = st.surface_clear_color();
    let dst = std::slice::from_raw_parts_mut(dst_rgba, (w as usize) * (h as usize) * 4);
    grab_offscreen_rgba(
        &st.gpu,
        &st.program.grab_pipeline,
        &st.bind_group,
        clear,
        w as u32,
        h as u32,
        dst,
    )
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
    let mut dirty = false;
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
        EGFX_EV_POINTER_UP | EGFX_EV_POINTER_LEAVE | EGFX_EV_FOCUS_OUT => {
            if st.dragging {
                st.dragging = false;
                dirty = true;
            }
        }
        EGFX_EV_POINTER_MOVE => {
            st.mouse_xy = [ev.x as f32, ev.y as f32];
            if st.dragging {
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
            let delta = (ev.dy as f32).clamp(-10.0, 10.0);
            st.cam_zoom = (st.cam_zoom * (delta * 0.04).exp()).clamp(0.4, 3.0);
            dirty = true;
        }
        EGFX_EV_PINCH => {
            let factor = 1.0 + (ev.dy as f32).clamp(-0.5, 0.5);
            st.cam_zoom = (st.cam_zoom * factor).clamp(0.4, 3.0);
            dirty = true;
        }
        _ => {}
    }
    let redraw_target = if dirty {
        st.needs_once = true;
        if st.paused {
            Some((st.host, st.surf))
        } else {
            None
        }
    } else {
        None
    };
    drop(st);
    if let Some((host, surf)) = redraw_target {
        host_request_redraw(host, surf);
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

    // Shader compilation runs outside the surface mutex so CADisplayLink never
    // stalls while Naga compiles WGSL and request_redraw never re-enters locked.
    if m == "set-shader" || m == "set-preset" {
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
                    &format!("Unknown preset '{name}' (valid: crystal, nebula, terrain)"),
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
                    "adapter={}\nbackend={:?}\ndevice_type={:?}\nformat={:?}\npreset={}\nfps={:.1}\nframes={}\npaused={}\nspeed={:.2}\nwidth={}\nheight={}\n",
                    info.name,
                    info.backend,
                    info.device_type,
                    st.screen_format,
                    st.preset_name,
                    st.measured_fps,
                    st.frames,
                    if st.paused { 1 } else { 0 },
                    st.speed,
                    st.config.width,
                    st.config.height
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
