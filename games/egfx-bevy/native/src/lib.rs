//! `egfx-bevy-core`: Authentic Bevy ECS (`World`, `Schedule`, `Component`,
//! `Resource`, `Query`) driving a zero-copy 3D hardware depth-buffered scene
//! directly on Emacs's `egfx` surface by reusing `egfx-wgpu-core` `rlib`.

use bevy_ecs::prelude::*;
use egfx_wgpu_core::abi::*;
use egfx_wgpu_core::gpu::{create_surface_from_egfx, get_shared_gpu, GpuShared};
use egfx_wgpu_core::mesh3d::{mat4_look_at, mat4_mul, mat4_perspective, mat4_trs, Mesh3dRenderer, MeshUniforms, MeshVertex};
use glam::{Mat3, Quat, Vec3};
use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::{Arc, Mutex};

const EGFX_BEVY_NATIVE_VERSION: i32 = 1;

#[derive(Component, Clone)]
struct NameTag(String);

#[derive(Component, Copy, Clone)]
struct Transform3d {
    pos: Vec3,
    rot: Quat,
    scale: Vec3,
}

#[derive(Component, Copy, Clone)]
struct BoxVisual {
    half: Vec3,
    color: [f32; 3],
}

#[derive(Component, Copy, Clone)]
struct OrbitMotion {
    radius: f32,
    speed: f32,
    phase: f32,
    base_y: f32,
    spin: Vec3,
}

#[derive(Component, Copy, Clone)]
struct DynamicBody {
    vel: Vec3,
}

#[derive(Resource, Default)]
struct SimClock {
    dt: f32,
    elapsed: f32,
}

fn orbit_system(clock: Res<SimClock>, mut q: Query<(&mut Transform3d, &OrbitMotion)>) {
    let t = clock.elapsed;
    let dt = clock.dt;
    for (mut tr, orb) in &mut q {
        if orb.radius > 0.001 {
            let a = orb.phase + t * orb.speed;
            tr.pos = Vec3::new(
                a.cos() * orb.radius,
                orb.base_y + (t * 2.1 + orb.phase).sin() * 0.22,
                a.sin() * orb.radius,
            );
        }
        let dq = Quat::from_euler(
            glam::EulerRot::YXZ,
            orb.spin.y * dt,
            orb.spin.x * dt,
            orb.spin.z * dt,
        );
        tr.rot = (dq * tr.rot).normalize();
    }
}

fn bounce_physics_system(clock: Res<SimClock>, mut q: Query<(&mut Transform3d, &mut DynamicBody, &BoxVisual)>) {
    let dt = clock.dt;
    for (mut tr, mut body, vis) in &mut q {
        body.vel.y -= 9.8 * dt;
        tr.pos += body.vel * dt;
        let floor_y = -0.95 + vis.half.y * tr.scale.y;
        if tr.pos.y < floor_y {
            tr.pos.y = floor_y;
            body.vel.y = body.vel.y.abs() * 0.68;
            if body.vel.y < 0.25 {
                body.vel.y = 0.0;
            }
            body.vel.x *= 0.94;
            body.vel.z *= 0.94;
        }
        let dq = Quat::from_rotation_y(0.9 * dt);
        tr.rot = (dq * tr.rot).normalize();
    }
}

fn push_transformed_box(
    verts: &mut Vec<MeshVertex>,
    indices: &mut Vec<u32>,
    tr: &Transform3d,
    vis: &BoxVisual,
) {
    let faces: [([f32; 3], [[f32; 3]; 4]); 6] = [
        ([0.0, 0.0, 1.0], [[-1.0, -1.0, 1.0], [1.0, -1.0, 1.0], [1.0, 1.0, 1.0], [-1.0, 1.0, 1.0]]),
        ([0.0, 0.0, -1.0], [[1.0, -1.0, -1.0], [-1.0, -1.0, -1.0], [-1.0, 1.0, -1.0], [1.0, 1.0, -1.0]]),
        ([1.0, 0.0, 0.0], [[1.0, -1.0, 1.0], [1.0, -1.0, -1.0], [1.0, 1.0, -1.0], [1.0, 1.0, 1.0]]),
        ([-1.0, 0.0, 0.0], [[-1.0, -1.0, -1.0], [-1.0, -1.0, 1.0], [-1.0, 1.0, 1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, 1.0, 0.0], [[-1.0, 1.0, 1.0], [1.0, 1.0, 1.0], [1.0, 1.0, -1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, -1.0, 0.0], [[-1.0, -1.0, -1.0], [1.0, -1.0, -1.0], [1.0, -1.0, 1.0], [-1.0, -1.0, 1.0]]),
    ];
    let rot_m = Mat3::from_quat(tr.rot);
    for (n, corners) in faces {
        let base = verts.len() as u32;
        let wn = (rot_m * Vec3::from_array(n)).normalize_or_zero();
        for c in corners {
            let local = Vec3::new(
                c[0] * vis.half.x * tr.scale.x,
                c[1] * vis.half.y * tr.scale.y,
                c[2] * vis.half.z * tr.scale.z,
            );
            let wp = tr.pos + rot_m * local;
            verts.push(MeshVertex {
                pos: wp.to_array(),
                normal: wn.to_array(),
                color: vis.color,
            });
        }
        indices.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
    }
}

fn populate_default_world(world: &mut World) {
    world.clear_entities();
    // Stepped stone arena floor
    world.spawn((
        NameTag("arena_floor".to_string()),
        Transform3d { pos: Vec3::new(0.0, -1.15, 0.0), rot: Quat::IDENTITY, scale: Vec3::ONE },
        BoxVisual { half: Vec3::new(4.2, 0.20, 4.2), color: [0.14, 0.19, 0.28] },
    ));
    world.spawn((
        NameTag("inner_plinth".to_string()),
        Transform3d { pos: Vec3::new(0.0, -0.88, 0.0), rot: Quat::IDENTITY, scale: Vec3::ONE },
        BoxVisual { half: Vec3::new(2.0, 0.10, 2.0), color: [0.20, 0.27, 0.39] },
    ));
    // Central rotating Bevy core crystal monolith
    world.spawn((
        NameTag("bevy_core".to_string()),
        Transform3d { pos: Vec3::new(0.0, 0.35, 0.0), rot: Quat::IDENTITY, scale: Vec3::ONE },
        BoxVisual { half: Vec3::new(0.68, 0.68, 0.68), color: [0.22, 0.76, 0.98] },
        OrbitMotion { radius: 0.0, speed: 0.0, phase: 0.0, base_y: 0.35, spin: Vec3::new(0.45, 0.95, 0.25) },
    ));
    // Orbiting satellite cubes representing live Bevy ECS entities
    let satellites: [(&str, f32, f32, f32, [f32; 3]); 5] = [
        ("sat_amber",   2.2,  0.85, 0.0,  [0.98, 0.58, 0.22]),
        ("sat_emerald", 2.2,  0.85, 1.26, [0.24, 0.86, 0.58]),
        ("sat_violet",  2.2,  0.85, 2.51, [0.74, 0.44, 0.98]),
        ("sat_rose",    2.2,  0.85, 3.77, [0.96, 0.36, 0.58]),
        ("sat_gold",    2.2,  0.85, 5.03, [0.98, 0.84, 0.28]),
    ];
    for (name, radius, speed, phase, color) in satellites {
        world.spawn((
            NameTag(name.to_string()),
            Transform3d { pos: Vec3::new(radius, 0.45, 0.0), rot: Quat::IDENTITY, scale: Vec3::ONE },
            BoxVisual { half: Vec3::new(0.32, 0.32, 0.32), color },
            OrbitMotion {
                radius,
                speed,
                phase,
                base_y: 0.45,
                spin: Vec3::new(1.1, 1.6, 0.7),
            },
        ));
    }
}

struct BevyState {
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    gpu: Arc<GpuShared>,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    configured: bool,
    mesh3d: Mesh3dRenderer,
    world: World,
    schedule: Schedule,
    verts_scratch: Vec<MeshVertex>,
    idx_scratch: Vec<u32>,

    paused: bool,
    elapsed: f64,
    last_time: f64,
    frames: u64,
    fps_win_start: f64,
    fps_win_frames: u32,
    measured_fps: f64,
    needs_once: bool,
    spawn_counter: u32,

    cam_yaw: f32,
    cam_pitch: f32,
    cam_zoom: f32,
    dragging: bool,
    last_mx: f64,
    last_my: f64,
}

unsafe impl Send for BevyState {}

struct BevyCtx {
    inner: Mutex<BevyState>,
}

impl BevyState {
    fn now_sec(&self) -> f64 {
        unsafe { (*self.host).now_sec.map(|f| f()).unwrap_or(0.0) }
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

    fn sync_ecs_mesh(&mut self) {
        self.verts_scratch.clear();
        self.idx_scratch.clear();
        let mut q = self.world.query::<(&Transform3d, &BoxVisual)>();
        for (tr, vis) in q.iter(&self.world) {
            push_transformed_box(&mut self.verts_scratch, &mut self.idx_scratch, tr, vis);
        }
        if !self.verts_scratch.is_empty() && !self.idx_scratch.is_empty() {
            self.mesh3d
                .set_mesh(&self.gpu.device, &self.verts_scratch, &self.idx_scratch);
        }
    }

    fn render_3d(&mut self, enc: &mut wgpu::CommandEncoder, view: &wgpu::TextureView, w: u32, h: u32, grab: bool) {
        let dist = 8.4 / self.cam_zoom.clamp(0.35, 3.5);
        let ay = self.cam_yaw;
        let ap = (self.cam_pitch + 0.42).clamp(0.10, 1.35);
        let eye = [
            dist * ap.cos() * ay.sin(),
            dist * ap.sin(),
            dist * ap.cos() * ay.cos(),
        ];
        let proj = mat4_perspective(45.0f32.to_radians(), (w.max(1) as f32) / (h.max(1) as f32), 0.1, 100.0);
        let vmat = mat4_look_at(eye, [0.0, 0.1, 0.0], [0.0, 1.0, 0.0]);
        let u = MeshUniforms {
            view_proj: mat4_mul(proj, vmat),
            model: mat4_trs([0.0, 0.0, 0.0], 0.0, 0.0, [1.0, 1.0, 1.0]),
            light_dir: [0.55, 0.88, 0.42, 0.0],
            cam_pos: [eye[0], eye[1], eye[2], 1.0],
        };
        self.gpu
            .queue
            .write_buffer(&self.mesh3d.uniform_buf, 0, bytemuck::bytes_of(&u));
        self.mesh3d.ensure_depth(&self.gpu.device, w, h);
        let dview = self.mesh3d.depth_view.as_ref().unwrap();
        let pipe = if grab {
            &self.mesh3d.grab_pipeline
        } else {
            &self.mesh3d.screen_pipeline
        };
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("egfx-bevy 3d pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: 0.035,
                        g: 0.055,
                        b: 0.105,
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
        rp.set_bind_group(0, &self.mesh3d.bind_group, &[]);
        rp.set_vertex_buffer(0, self.mesh3d.vbuf.slice(..));
        rp.set_index_buffer(self.mesh3d.ibuf.slice(..), wgpu::IndexFormat::Uint32);
        rp.draw_indexed(0..self.mesh3d.index_count, 0, 0..1);
    }
}

unsafe fn host_request_redraw(host: *const EgfxHostApi, surf: *mut EgfxSurface) {
    if !host.is_null() && !surf.is_null() {
        if let Some(f) = (*host).request_redraw {
            f(surf);
        }
    }
}

unsafe extern "C" fn bevy_create(
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    _gpu_desc: *const EgfxGpuDesc,
    _init_args: *const c_char,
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
        .or_else(|| caps.formats.iter().copied().find(|f| *f == wgpu::TextureFormat::Rgba8Unorm))
        .unwrap_or(caps.formats[0]);
    let alpha_mode = caps
        .alpha_modes
        .iter()
        .copied()
        .find(|m| *m == wgpu::CompositeAlphaMode::PreMultiplied)
        .or_else(|| caps.alpha_modes.iter().copied().find(|m| *m == wgpu::CompositeAlphaMode::Opaque))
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

    let mut world = World::new();
    world.insert_resource(SimClock::default());
    populate_default_world(&mut world);

    let mut schedule = Schedule::default();
    schedule.add_systems((orbit_system, bounce_physics_system));

    let mesh3d = Mesh3dRenderer::new(&gpu.device, screen_format);
    let now = (*host).now_sec.map(|f| f()).unwrap_or(0.0);
    let mut st = BevyState {
        surf,
        host,
        gpu,
        surface,
        config,
        configured: false,
        mesh3d,
        world,
        schedule,
        verts_scratch: Vec::with_capacity(512),
        idx_scratch: Vec::with_capacity(1024),
        paused: false,
        elapsed: 0.0,
        last_time: now,
        frames: 0,
        fps_win_start: now,
        fps_win_frames: 0,
        measured_fps: 0.0,
        needs_once: true,
        spawn_counter: 0,
        cam_yaw: 0.55,
        cam_pitch: 0.14,
        cam_zoom: 1.0,
        dragging: false,
        last_mx: 0.0,
        last_my: 0.0,
    };
    st.sync_ecs_mesh();
    Box::into_raw(Box::new(BevyCtx { inner: Mutex::new(st) })) as *mut c_void
}

unsafe extern "C" fn bevy_resize(user: *mut c_void, phys_w: c_int, phys_h: c_int, _scale: f64) {
    if user.is_null() || phys_w <= 0 || phys_h <= 0 {
        return;
    }
    let ctx = &*(user as *const BevyCtx);
    if let Ok(mut st) = ctx.inner.lock() {
        st.ensure_configured(phys_w as u32, phys_h as u32);
        st.needs_once = true;
    }
}

unsafe extern "C" fn bevy_needs_redraw(user: *mut c_void) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    ctx.inner
        .lock()
        .map(|st| !st.paused || st.needs_once)
        .unwrap_or(false)
}

unsafe extern "C" fn bevy_render(
    user: *mut c_void,
    phys_w: c_int,
    phys_h: c_int,
    visible: bool,
) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return false;
    };
    let now = st.now_sec();
    if !visible || phys_w <= 0 || phys_h <= 0 {
        st.last_time = now;
        return true;
    }
    let dt = (now - st.last_time).clamp(0.0, 0.05) as f32;
    st.last_time = now;
    if !st.paused {
        st.elapsed += dt as f64;
        let el = st.elapsed as f32;
        if let Some(mut clk) = st.world.get_resource_mut::<SimClock>() {
            clk.dt = dt;
            clk.elapsed = el;
        }
        let s = &mut *st;
        s.schedule.run(&mut s.world);
    }
    st.needs_once = false;
    st.sync_ecs_mesh();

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
    let view = frame.texture.create_view(&wgpu::TextureViewDescriptor::default());
    let mut enc = st.gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
        label: Some("egfx-bevy render"),
    });
    st.render_3d(&mut enc, &view, phys_w as u32, phys_h as u32, false);
    st.gpu.queue.submit(Some(enc.finish()));
    frame.present();

    st.frames += 1;
    st.fps_win_frames += 1;
    let win_dt = now - st.fps_win_start;
    let emit_info = if win_dt >= 0.5 {
        st.measured_fps = (st.fps_win_frames as f64) / win_dt;
        st.fps_win_start = now;
        st.fps_win_frames = 0;
        let entities = st.world.entities().len() as i64;
        Some((st.host, st.surf, st.measured_fps, entities, st.paused))
    } else {
        None
    };
    drop(st);
    if let Some((host, surf, fps, entities, paused)) = emit_info {
        if !host.is_null() && !surf.is_null() {
            if let Some(emit) = (*host).emit_event {
                let kvs = [
                    EgfxKv {
                        key: b"fps\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_DOUBLE, owned: false, as_val: EgfxValUnion { d: fps } },
                    },
                    EgfxKv {
                        key: b"entities\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: entities } },
                    },
                    EgfxKv {
                        key: b"paused\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_BOOL, owned: false, as_val: EgfxValUnion { b: paused } },
                    },
                ];
                emit(surf, b"stats\0".as_ptr() as *const c_char, kvs.as_ptr(), kvs.len());
            }
        }
    }
    true
}

unsafe extern "C" fn bevy_grab_rgba(user: *mut c_void, w: c_int, h: c_int, dst_rgba: *mut u8) -> bool {
    if user.is_null() || dst_rgba.is_null() || w <= 0 || h <= 0 {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return false;
    };
    let uw = w as u32;
    let uh = h as u32;
    let tex = st.gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("egfx-bevy grab rt"),
        size: wgpu::Extent3d { width: uw, height: uh, depth_or_array_layers: 1 },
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
    let staging = st.gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("egfx-bevy grab staging"),
        size: (padded_bpr as u64) * (uh as u64),
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let mut enc = st.gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
        label: Some("egfx-bevy grab enc"),
    });
    st.render_3d(&mut enc, &view, uw, uh, true);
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
        wgpu::Extent3d { width: uw, height: uh, depth_or_array_layers: 1 },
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
    for y in 0..(uh as usize) {
        let s = y * (padded_bpr as usize);
        let d = y * (unpadded_bpr as usize);
        dst[d..d + (unpadded_bpr as usize)].copy_from_slice(&mapped[s..s + (unpadded_bpr as usize)]);
    }
    drop(mapped);
    staging.unmap();
    true
}

unsafe extern "C" fn bevy_on_input(user: *mut c_void, ev: *const EgfxInputEvent) {
    if user.is_null() || ev.is_null() {
        return;
    }
    let ev = &*ev;
    let ctx = &*(user as *const BevyCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return;
    };
    let mut dirty = false;
    match ev.ev_type {
        EGFX_EV_POINTER_DOWN if ev.code == 1 => {
            st.dragging = true;
            st.last_mx = ev.x;
            st.last_my = ev.y;
        }
        EGFX_EV_POINTER_UP | EGFX_EV_POINTER_LEAVE | EGFX_EV_FOCUS_OUT => {
            st.dragging = false;
        }
        EGFX_EV_POINTER_MOVE if st.dragging => {
            let dx = (ev.x - st.last_mx) as f32;
            let dy = (ev.y - st.last_my) as f32;
            st.last_mx = ev.x;
            st.last_my = ev.y;
            st.cam_yaw += dx * 0.008;
            st.cam_pitch = (st.cam_pitch + dy * 0.006).clamp(-0.3, 1.0);
            dirty = true;
        }
        EGFX_EV_WHEEL => {
            let delta = (ev.dy as f32).clamp(-10.0, 10.0);
            st.cam_zoom = (st.cam_zoom * (delta * 0.04).exp()).clamp(0.4, 3.0);
            dirty = true;
        }
        _ => {}
    }
    let redraw = if dirty && st.paused {
        st.needs_once = true;
        Some((st.host, st.surf))
    } else {
        None
    };
    drop(st);
    if let Some((host, surf)) = redraw {
        host_request_redraw(host, surf);
    }
}

unsafe extern "C" fn bevy_call(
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
    let Ok(m) = CStr::from_ptr(method).to_str() else {
        return false;
    };
    let ctx = &*(user as *const BevyCtx);
    let mut redraw: Option<(*const EgfxHostApi, *mut EgfxSurface)> = None;
    let ok = {
        let Ok(mut st) = ctx.inner.lock() else {
            write_err(err_buf, err_cap, "egfx-bevy mutex poisoned");
            return false;
        };
        match m {
            "spawn-box" => {
                let x = arg_as_f64(args, nargs, 0).unwrap_or(0.0) as f32;
                let y = arg_as_f64(args, nargs, 1).unwrap_or(2.8) as f32;
                let z = arg_as_f64(args, nargs, 2).unwrap_or(0.0) as f32;
                let sz = arg_as_f64(args, nargs, 3).unwrap_or(0.30).clamp(0.1, 1.5) as f32;
                let r = arg_as_f64(args, nargs, 4).unwrap_or(0.32) as f32;
                let g = arg_as_f64(args, nargs, 5).unwrap_or(0.88) as f32;
                let b = arg_as_f64(args, nargs, 6).unwrap_or(0.98) as f32;
                st.spawn_counter += 1;
                let label = format!("cube_{}", st.spawn_counter);
                let ent = st.world.spawn((
                    NameTag(label),
                    Transform3d { pos: Vec3::new(x, y, z), rot: Quat::IDENTITY, scale: Vec3::ONE },
                    BoxVisual { half: Vec3::splat(sz), color: [r, g, b] },
                    DynamicBody { vel: Vec3::new(0.0, 1.2, 0.0) },
                ));
                let id = ent.id().index() as i64;
                st.sync_ecs_mesh();
                st.needs_once = true;
                redraw = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_INT;
                (*out).as_val = EgfxValUnion { i: id };
                true
            }
            "inspect-world" => {
                let mut lines = String::new();
                let mut q = st.world.query::<(Entity, &NameTag, &Transform3d, &BoxVisual)>();
                for (ent, name, tr, vis) in q.iter(&st.world) {
                    lines.push_str(&format!(
                        "#{} {:<14} pos=({:+.2},{:+.2},{:+.2}) size={:.2} rgb=({:.2},{:.2},{:.2})\n",
                        ent.index(),
                        name.0,
                        tr.pos.x,
                        tr.pos.y,
                        tr.pos.z,
                        vis.half.x * 2.0,
                        vis.color[0],
                        vis.color[1],
                        vis.color[2]
                    ));
                }
                write_owned_string(&mut *out, &lines);
                true
            }
            "reset-world" => {
                populate_default_world(&mut st.world);
                st.spawn_counter = 0;
                st.sync_ecs_mesh();
                st.needs_once = true;
                redraw = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "set-paused" => {
                let next = arg_as_bool(args, nargs, 0).unwrap_or(!st.paused);
                st.paused = next;
                st.last_time = st.now_sec();
                st.needs_once = true;
                redraw = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: next };
                true
            }
            "reset-camera" => {
                st.cam_yaw = 0.55;
                st.cam_pitch = 0.14;
                st.cam_zoom = 1.0;
                st.needs_once = true;
                redraw = Some((st.host, st.surf));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "stats" => {
                let text = format!(
                    "adapter={}\nfps={:.1}\nframes={}\nentities={}\npaused={}\nwidth={}\nheight={}\n",
                    st.gpu.adapter_info.name,
                    st.measured_fps,
                    st.frames,
                    st.world.entities().len(),
                    if st.paused { 1 } else { 0 },
                    st.config.width,
                    st.config.height
                );
                write_owned_string(&mut *out, &text);
                true
            }
            _ => {
                write_err(err_buf, err_cap, &format!("Unknown egfx-bevy method: {m}"));
                false
            }
        }
    };
    if let Some((host, surf)) = redraw {
        host_request_redraw(host, surf);
    }
    ok
}

unsafe extern "C" fn bevy_destroy(user: *mut c_void) {
    if !user.is_null() {
        let _ = Box::from_raw(user as *mut BevyCtx);
    }
}

static BEVY_VTABLE: EgfxProviderVtable = EgfxProviderVtable {
    abi_version: EGFX_ABI_VERSION,
    name: b"egfx-bevy\0".as_ptr() as *const c_char,
    create: Some(bevy_create),
    resize: Some(bevy_resize),
    render: Some(bevy_render),
    grab_rgba: Some(bevy_grab_rgba),
    on_input: Some(bevy_on_input),
    destroy: Some(bevy_destroy),
    needs_redraw: Some(bevy_needs_redraw),
    call: Some(bevy_call),
};

#[no_mangle]
pub extern "C" fn egfx_bevy_native_version() -> i32 {
    EGFX_BEVY_NATIVE_VERSION
}

#[no_mangle]
pub extern "C" fn egfx_bevy_native_available() -> bool {
    get_shared_gpu().is_some()
}

#[no_mangle]
pub unsafe extern "C" fn egfx_bevy_register_egfx(host: *const EgfxHostApi) -> bool {
    if host.is_null() || (*host).abi_version != EGFX_ABI_VERSION {
        return false;
    }
    if let Some(reg) = (*host).register_provider {
        reg(&BEVY_VTABLE)
    } else {
        false
    }
}
