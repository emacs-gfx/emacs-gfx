//! Zero-copy `wgpu` Device singleton, raw-window-handle Surface adoption,
//! swapchain present-mode selection, and hot-reloadable WGSL pipeline compiler.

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

/// Prefer non-blocking swapchain presentation modes so Emacs's main thread
/// never stalls inside `nextDrawable`/`present` when paced externally at 60 Hz.
pub fn select_present_mode(modes: &[wgpu::PresentMode]) -> wgpu::PresentMode {
    if modes.contains(&wgpu::PresentMode::Mailbox) {
        wgpu::PresentMode::Mailbox
    } else if modes.contains(&wgpu::PresentMode::Immediate) {
        wgpu::PresentMode::Immediate
    } else if modes.contains(&wgpu::PresentMode::AutoNoVsync) {
        wgpu::PresentMode::AutoNoVsync
    } else if modes.contains(&wgpu::PresentMode::Fifo) {
        wgpu::PresentMode::Fifo
    } else {
        wgpu::PresentMode::AutoVsync
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{align_of, offset_of, size_of};

    #[test]
    fn shader_uniforms_matches_wgsl_std140_layout() {
        assert_eq!(size_of::<ShaderUniforms>(), 64);
        assert_eq!(size_of::<ShaderUniforms>() % 16, 0);
        assert!(align_of::<ShaderUniforms>() >= 4);
        assert_eq!(offset_of!(ShaderUniforms, resolution), 0);
        assert_eq!(offset_of!(ShaderUniforms, time), 8);
        assert_eq!(offset_of!(ShaderUniforms, dt), 12);
        assert_eq!(offset_of!(ShaderUniforms, mouse), 16);
        assert_eq!(offset_of!(ShaderUniforms, camera), 32);
        assert_eq!(offset_of!(ShaderUniforms, params), 48);

        let u = ShaderUniforms {
            resolution: [1280.0, 720.0],
            time: 3.5,
            dt: 0.016,
            mouse: [10.0, 20.0, -1.0, -1.0],
            camera: [0.35, 0.08, 1.0, 42.0],
            params: [0.1, 0.2, 0.3, 0.4],
        };
        let bytes = bytemuck::bytes_of(&u);
        assert_eq!(bytes.len(), 64);
        let roundtrip: &ShaderUniforms = bytemuck::from_bytes(bytes);
        assert_eq!(roundtrip.resolution, [1280.0, 720.0]);
        assert_eq!(roundtrip.params, [0.1, 0.2, 0.3, 0.4]);
    }

    #[test]
    fn select_present_mode_prefers_non_blocking() {
        use wgpu::PresentMode;
        assert_eq!(
            select_present_mode(&[PresentMode::Fifo, PresentMode::Immediate, PresentMode::Mailbox]),
            PresentMode::Mailbox
        );
        assert_eq!(
            select_present_mode(&[PresentMode::Fifo, PresentMode::Immediate]),
            PresentMode::Immediate
        );
        assert_eq!(
            select_present_mode(&[PresentMode::Fifo, PresentMode::AutoNoVsync]),
            PresentMode::AutoNoVsync
        );
        assert_eq!(
            select_present_mode(&[PresentMode::Fifo]),
            PresentMode::Fifo
        );
        assert_eq!(select_present_mode(&[]), PresentMode::AutoVsync);
    }
}
