//! Zero-copy `wgpu` Device singleton, raw-window-handle Surface adoption,
//! hot-reloadable WGSL pipeline compiler, and GPU offscreen snapshot readback.

use crate::abi::EgfxRawWindowHandle;
#[cfg(target_os = "windows")]
use crate::abi::EGFX_PLATFORM_WIN32;
#[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
use crate::abi::{EGFX_PLATFORM_WAYLAND, EGFX_PLATFORM_X11};
#[cfg(target_os = "macos")]
use crate::abi::EGFX_PLATFORM_MACOS;
use crate::shaders::assemble_wgsl;

use bytemuck::{Pod, Zeroable};
use std::sync::{Arc, OnceLock};

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
pub struct ShaderUniforms {
    pub resolution: [f32; 2],
    pub time: f32,
    pub dt: f32,
    pub mouse: [f32; 4],
    pub camera: [f32; 4],
    pub params: [f32; 4],
}

pub struct GpuShared {
    pub instance: wgpu::Instance,
    pub adapter: wgpu::Adapter,
    pub device: wgpu::Device,
    pub queue: wgpu::Queue,
    pub bind_group_layout: wgpu::BindGroupLayout,
    pub pipeline_layout: wgpu::PipelineLayout,
    pub adapter_info: wgpu::AdapterInfo,
}

static GPU_SHARED: OnceLock<Option<Arc<GpuShared>>> = OnceLock::new();

pub fn get_shared_gpu() -> Option<Arc<GpuShared>> {
    GPU_SHARED
        .get_or_init(|| {
            let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
                backends: wgpu::Backends::PRIMARY,
                ..Default::default()
            });
            let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
                power_preference: wgpu::PowerPreference::HighPerformance,
                compatible_surface: None,
                force_fallback_adapter: false,
            }))?;
            let adapter_info = adapter.get_info();
            let (device, queue) = pollster::block_on(adapter.request_device(
                &wgpu::DeviceDescriptor {
                    label: Some("egfx-wgpu device"),
                    required_features: wgpu::Features::empty(),
                    required_limits: wgpu::Limits::downlevel_defaults()
                        .using_resolution(adapter.limits()),
                    memory_hints: wgpu::MemoryHints::Performance,
                },
                None,
            ))
            .ok()?;

            let bind_group_layout =
                device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                    label: Some("egfx-wgpu uniforms bgl"),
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
            let pipeline_layout =
                device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                    label: Some("egfx-wgpu pipeline layout"),
                    bind_group_layouts: &[&bind_group_layout],
                    push_constant_ranges: &[],
                });

            Some(Arc::new(GpuShared {
                instance,
                adapter,
                device,
                queue,
                bind_group_layout,
                pipeline_layout,
                adapter_info,
            }))
        })
        .clone()
}

/// Adopt `egfx`'s OS native surface handle directly into a zero-copy `wgpu::Surface`.
///
/// # Safety
/// The caller must guarantee the `wgpu::Surface<'static>` is dropped inside
/// `vtable->destroy` before `egfx` releases the underlying OS view/layer/window.
pub unsafe fn create_surface_from_egfx(
    instance: &wgpu::Instance,
    raw: &EgfxRawWindowHandle,
) -> Result<wgpu::Surface<'static>, String> {
    #[cfg(target_os = "macos")]
    {
        if raw.platform != EGFX_PLATFORM_MACOS {
            return Err(format!("Expected macOS handle, got platform {}", raw.platform));
        }
        let ca_layer = raw.handle.macos.ca_layer;
        if ca_layer.is_null() {
            return Err("egfx macOS CAMetalLayer handle is null".to_string());
        }
        return instance
            .create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(ca_layer))
            .map_err(|e| format!("wgpu macOS surface error: {e}"));
    }

    #[cfg(target_os = "windows")]
    {
        use raw_window_handle::{
            RawDisplayHandle, RawWindowHandle, Win32WindowHandle, WindowsDisplayHandle,
        };
        use std::num::NonZeroIsize;
        if raw.platform != EGFX_PLATFORM_WIN32 {
            return Err(format!("Expected Win32 handle, got platform {}", raw.platform));
        }
        let hwnd = NonZeroIsize::new(raw.handle.win32.hwnd as isize)
            .ok_or_else(|| "egfx Win32 HWND is null".to_string())?;
        let mut wh = Win32WindowHandle::new(hwnd);
        wh.hinstance = NonZeroIsize::new(raw.handle.win32.hinstance as isize);
        return instance
            .create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
                raw_display_handle: RawDisplayHandle::Windows(WindowsDisplayHandle::new()),
                raw_window_handle: RawWindowHandle::Win32(wh),
            })
            .map_err(|e| format!("wgpu Win32 surface error: {e}"));
    }

    #[cfg(target_os = "linux")]
    {
        use raw_window_handle::{
            RawDisplayHandle, RawWindowHandle, WaylandDisplayHandle, WaylandWindowHandle,
            XlibDisplayHandle, XlibWindowHandle,
        };
        use std::ptr::NonNull;
        if raw.platform == EGFX_PLATFORM_X11 {
            let dpy = NonNull::new(raw.handle.x11.display);
            let dh = XlibDisplayHandle::new(dpy, 0);
            let wh = XlibWindowHandle::new(raw.handle.x11.window);
            return instance
                .create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
                    raw_display_handle: RawDisplayHandle::Xlib(dh),
                    raw_window_handle: RawWindowHandle::Xlib(wh),
                })
                .map_err(|e| format!("wgpu X11 surface error: {e}"));
        }
        if raw.platform == EGFX_PLATFORM_WAYLAND {
            let dpy = NonNull::new(raw.handle.wayland.wl_display)
                .ok_or_else(|| "egfx wl_display is null".to_string())?;
            let surf = NonNull::new(raw.handle.wayland.wl_surface)
                .ok_or_else(|| "egfx wl_surface is null".to_string())?;
            return instance
                .create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
                    raw_display_handle: RawDisplayHandle::Wayland(WaylandDisplayHandle::new(dpy)),
                    raw_window_handle: RawWindowHandle::Wayland(WaylandWindowHandle::new(surf)),
                })
                .map_err(|e| format!("wgpu Wayland surface error: {e}"));
        }
        return Err(format!("Unsupported Linux handle platform {}", raw.platform));
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        let _ = (instance, raw);
        Err("Unsupported OS platform for egfx-wgpu".to_string())
    }
}

pub struct CompiledProgram {
    pub screen_pipeline: wgpu::RenderPipeline,
    pub grab_pipeline: wgpu::RenderPipeline,
}

/// Safely compile a WGSL shader into paired screen + offscreen-grab pipelines,
/// trapping all GPU validation errors without panicking Emacs.
pub fn compile_wgsl_program(
    gpu: &GpuShared,
    user_wgsl: &str,
    screen_format: wgpu::TextureFormat,
) -> Result<CompiledProgram, String> {
    let full_src = assemble_wgsl(user_wgsl);
    gpu.device.push_error_scope(wgpu::ErrorFilter::Validation);

    let module = gpu.device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("egfx-wgpu user shader"),
        source: wgpu::ShaderSource::Wgsl(full_src.into()),
    });

    let make_pipe = |fmt: wgpu::TextureFormat| -> wgpu::RenderPipeline {
        gpu.device
            .create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some("egfx-wgpu pipeline"),
                layout: Some(&gpu.pipeline_layout),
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

    if let Some(err) = pollster::block_on(gpu.device.pop_error_scope()) {
        return Err(format!("WGSL validation error: {err}"));
    }

    Ok(CompiledProgram {
        screen_pipeline,
        grab_pipeline,
    })
}

/// Render current shader offscreen into `Rgba8Unorm` and read back tightly packed RGBA8 bytes.
pub fn grab_offscreen_rgba(
    gpu: &GpuShared,
    pipeline: &wgpu::RenderPipeline,
    bind_group: &wgpu::BindGroup,
    clear: wgpu::Color,
    w: u32,
    h: u32,
    dst: &mut [u8],
) -> bool {
    if w == 0 || h == 0 || dst.len() < (w as usize) * (h as usize) * 4 {
        return false;
    }
    let tex = gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("egfx-wgpu grab rt"),
        size: wgpu::Extent3d {
            width: w,
            height: h,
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

    let unpadded_bpr = w * 4;
    let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
    let padded_bpr = ((unpadded_bpr + align - 1) / align) * align;
    let buf_size = (padded_bpr as u64) * (h as u64);

    let staging = gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("egfx-wgpu grab staging"),
        size: buf_size,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let mut enc = gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("egfx-wgpu grab encoder"),
        });
    {
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("egfx-wgpu grab pass"),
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
        rp.set_pipeline(pipeline);
        rp.set_bind_group(0, bind_group, &[]);
        rp.draw(0..3, 0..1);
    }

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
                rows_per_image: Some(h),
            },
        },
        wgpu::Extent3d {
            width: w,
            height: h,
            depth_or_array_layers: 1,
        },
    );

    gpu.queue.submit(Some(enc.finish()));

    let slice = staging.slice(..);
    let (tx, rx) = std::sync::mpsc::channel();
    slice.map_async(wgpu::MapMode::Read, move |res| {
        let _ = tx.send(res);
    });
    gpu.device.poll(wgpu::Maintain::Wait);
    if !matches!(rx.recv(), Ok(Ok(()))) {
        return false;
    }

    let mapped = slice.get_mapped_range();
    let row_bytes = unpadded_bpr as usize;
    let pitch = padded_bpr as usize;
    for y in 0..(h as usize) {
        let src_off = y * pitch;
        let dst_off = y * row_bytes;
        dst[dst_off..dst_off + row_bytes].copy_from_slice(&mapped[src_off..src_off + row_bytes]);
    }
    drop(mapped);
    staging.unmap();
    true
}
