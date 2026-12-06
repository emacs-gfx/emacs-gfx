//! Exact C-ABI v3 bindings for `egfx_abi.h` (zero external bindgen needed).
//!
//! Publicly re-exported so external Rust games and engines can depend on
//! `egfx-wgpu-core` directly and adopt `egfx`'s raw window handles.

use std::ffi::{c_char, c_int, c_ulong, c_void};

pub const EGFX_ABI_VERSION: u32 = 3;

pub const EGFX_PLATFORM_UNKNOWN: u32 = 0;
pub const EGFX_PLATFORM_MACOS: u32 = 1;
pub const EGFX_PLATFORM_X11: u32 = 2;
pub const EGFX_PLATFORM_WAYLAND: u32 = 3;
pub const EGFX_PLATFORM_WIN32: u32 = 4;
pub const EGFX_PLATFORM_GTK: u32 = 5;

pub const EGFX_EV_POINTER_MOVE: u32 = 1;
pub const EGFX_EV_POINTER_DOWN: u32 = 2;
pub const EGFX_EV_POINTER_UP: u32 = 3;
pub const EGFX_EV_WHEEL: u32 = 4;
pub const EGFX_EV_PINCH: u32 = 5;
pub const EGFX_EV_KEY_DOWN: u32 = 6;
pub const EGFX_EV_KEY_UP: u32 = 7;
pub const EGFX_EV_POINTER_LEAVE: u32 = 8;
pub const EGFX_EV_FOCUS_IN: u32 = 9;
pub const EGFX_EV_FOCUS_OUT: u32 = 10;
pub const EGFX_EV_GAMEPAD_CONNECTED: u32 = 11;
pub const EGFX_EV_GAMEPAD_DISCONNECTED: u32 = 12;
pub const EGFX_EV_GAMEPAD_BUTTON_DOWN: u32 = 13;
pub const EGFX_EV_GAMEPAD_BUTTON_UP: u32 = 14;
pub const EGFX_EV_GAMEPAD_AXIS: u32 = 15;

pub const EGFX_VAL_NIL: u32 = 0;
pub const EGFX_VAL_BOOL: u32 = 1;
pub const EGFX_VAL_INT: u32 = 2;
pub const EGFX_VAL_DOUBLE: u32 = 3;
pub const EGFX_VAL_STRING: u32 = 4;
pub const EGFX_VAL_SYMBOL: u32 = 5;
pub const EGFX_VAL_FLOAT_ARRAY: u32 = 6;
pub const EGFX_VAL_BYTES: u32 = 7;

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxMacosHandle {
    pub ns_view: *mut c_void,
    pub ca_layer: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxX11Handle {
    pub display: *mut c_void,
    pub window: c_ulong,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxWaylandHandle {
    pub wl_display: *mut c_void,
    pub wl_surface: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxWin32Handle {
    pub hwnd: *mut c_void,
    pub hinstance: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxGtkHandle {
    pub gtk_widget: *mut c_void,
    pub gtk_window: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub union EgfxRawHandleUnion {
    pub macos: EgfxMacosHandle,
    pub x11: EgfxX11Handle,
    pub wayland: EgfxWaylandHandle,
    pub win32: EgfxWin32Handle,
    pub gtk: EgfxGtkHandle,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxRawWindowHandle {
    pub platform: u32,
    pub handle: EgfxRawHandleUnion,
}

#[repr(C)]
pub struct EgfxGpuDesc {
    pub api: u32,
    pub metal_device: *mut c_void,
    pub metal_layer: *mut c_void,
    pub d3d11_device: *mut c_void,
    pub d3d11_context: *mut c_void,
    pub dxgi_swapchain: *mut c_void,
    pub d3d11_composition: bool,
    pub vk_instance: *mut c_void,
    pub vk_physical_device: *mut c_void,
    pub vk_device: *mut c_void,
    pub vk_queue: *mut c_void,
    pub vk_queue_family: u32,
    pub vk_surface: u64,
    pub vk_get_instance_proc_addr:
        Option<unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void>,
    pub vk_get_device_proc_addr:
        Option<unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void>,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxInputEvent {
    pub ev_type: u32,
    pub x: f64,
    pub y: f64,
    pub dx: f64,
    pub dy: f64,
    pub code: u32,
    pub modifiers: u32,
    pub phase: u32,
    pub clicks: u32,
    pub key_utf8: [c_char; 16],
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxStrSlice {
    pub ptr: *const c_char,
    pub len: usize,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxF32Slice {
    pub ptr: *const f32,
    pub len: usize,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxByteSlice {
    pub ptr: *const u8,
    pub len: usize,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub union EgfxValUnion {
    pub b: bool,
    pub i: i64,
    pub d: f64,
    pub s: EgfxStrSlice,
    pub f32s: EgfxF32Slice,
    pub bytes: EgfxByteSlice,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxVal {
    pub kind: u32,
    pub owned: bool,
    pub as_val: EgfxValUnion,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxKv {
    pub key: *const c_char,
    pub value: EgfxVal,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct EgfxSurfaceState {
    pub bg_rgba: [f32; 4],
    pub mouse_x: f64,
    pub mouse_y: f64,
    pub mouse_down: bool,
    pub scale: f64,
    pub phys_w: c_int,
    pub phys_h: c_int,
    pub transparent: bool,
    pub fit_mode: u32,
    pub filter_mode: u32,
}

#[repr(C)]
pub struct EgfxSurface {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct EgfxHostApi {
    pub abi_version: u32,
    pub struct_size: u32,
    pub register_provider: Option<unsafe extern "C" fn(*const EgfxProviderVtable) -> bool>,
    pub request_redraw: Option<unsafe extern "C" fn(*mut EgfxSurface)>,
    pub report_presented: Option<unsafe extern "C" fn(*mut EgfxSurface)>,
    pub get_raw_handle:
        Option<unsafe extern "C" fn(*mut EgfxSurface, *mut EgfxRawWindowHandle) -> bool>,
    pub upload_pixels: Option<
        unsafe extern "C" fn(*mut EgfxSurface, *const u8, c_int, c_int, c_int, u32) -> bool,
    >,
    pub push_input_event: Option<unsafe extern "C" fn(*mut EgfxSurface, *const EgfxInputEvent)>,
    pub emit_event:
        Option<unsafe extern "C" fn(*mut EgfxSurface, *const c_char, *const EgfxKv, usize)>,
    pub run_on_gpu: Option<
        unsafe extern "C" fn(
            *mut EgfxSurface,
            Option<unsafe extern "C" fn(*mut c_void) -> bool>,
            *mut c_void,
        ) -> bool,
    >,
    pub now_sec: Option<unsafe extern "C" fn() -> f64>,
    pub get_surface_state:
        Option<unsafe extern "C" fn(*mut EgfxSurface, *mut EgfxSurfaceState)>,
}

#[repr(C)]
pub struct EgfxProviderVtable {
    pub abi_version: u32,
    pub name: *const c_char,
    pub create: Option<
        unsafe extern "C" fn(
            *mut EgfxSurface,
            *const EgfxHostApi,
            *const EgfxGpuDesc,
            *const c_char,
        ) -> *mut c_void,
    >,
    pub resize: Option<unsafe extern "C" fn(*mut c_void, c_int, c_int, f64)>,
    pub render: Option<unsafe extern "C" fn(*mut c_void, c_int, c_int, bool) -> bool>,
    pub grab_rgba: Option<unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut u8) -> bool>,
    pub on_input: Option<unsafe extern "C" fn(*mut c_void, *const EgfxInputEvent)>,
    pub destroy: Option<unsafe extern "C" fn(*mut c_void)>,
    pub needs_redraw: Option<unsafe extern "C" fn(*mut c_void) -> bool>,
    pub call: Option<
        unsafe extern "C" fn(
            *mut c_void,
            *const c_char,
            *const EgfxVal,
            usize,
            *mut EgfxVal,
            *mut c_char,
            usize,
        ) -> bool,
    >,
}

unsafe impl Sync for EgfxProviderVtable {}

extern "C" {
    fn malloc(size: usize) -> *mut c_void;
}

/// Allocate a NUL-terminated UTF-8 copy using libc `malloc` so `egfx_module.c`
/// can safely release it via libc `free` when `owned = true`.
pub unsafe fn write_owned_string(out: &mut EgfxVal, text: &str) {
    let bytes = text.as_bytes();
    let ptr = malloc(bytes.len() + 1) as *mut u8;
    if ptr.is_null() {
        out.kind = EGFX_VAL_NIL;
        out.owned = false;
        return;
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
    *ptr.add(bytes.len()) = 0;
    out.kind = EGFX_VAL_STRING;
    out.owned = true;
    out.as_val = EgfxValUnion {
        s: EgfxStrSlice {
            ptr: ptr as *const c_char,
            len: bytes.len(),
        },
    };
}

pub unsafe fn write_err(err_buf: *mut c_char, err_cap: usize, msg: &str) {
    if err_buf.is_null() || err_cap == 0 {
        return;
    }
    let bytes = msg.as_bytes();
    let n = bytes.len().min(err_cap - 1);
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), err_buf as *mut u8, n);
    *(err_buf as *mut u8).add(n) = 0;
}

pub unsafe fn arg_as_str<'a>(args: *const EgfxVal, nargs: usize, idx: usize) -> Option<&'a str> {
    if args.is_null() || idx >= nargs {
        return None;
    }
    let v = &*args.add(idx);
    if (v.kind == EGFX_VAL_STRING || v.kind == EGFX_VAL_SYMBOL) && !v.as_val.s.ptr.is_null() {
        let len = if v.as_val.s.len > 0 {
            v.as_val.s.len
        } else {
            std::ffi::CStr::from_ptr(v.as_val.s.ptr).to_bytes().len()
        };
        let slice = std::slice::from_raw_parts(v.as_val.s.ptr as *const u8, len);
        std::str::from_utf8(slice).ok()
    } else {
        None
    }
}

pub unsafe fn arg_as_f64(args: *const EgfxVal, nargs: usize, idx: usize) -> Option<f64> {
    if args.is_null() || idx >= nargs {
        return None;
    }
    let v = &*args.add(idx);
    match v.kind {
        EGFX_VAL_DOUBLE => Some(v.as_val.d),
        EGFX_VAL_INT => Some(v.as_val.i as f64),
        _ => None,
    }
}

pub unsafe fn arg_as_bool(args: *const EgfxVal, nargs: usize, idx: usize) -> Option<bool> {
    if args.is_null() || idx >= nargs {
        return None;
    }
    let v = &*args.add(idx);
    match v.kind {
        EGFX_VAL_BOOL => Some(v.as_val.b),
        EGFX_VAL_INT => Some(v.as_val.i != 0),
        EGFX_VAL_NIL => Some(false),
        _ => Some(true),
    }
}

pub unsafe fn arg_as_f32_slice<'a>(
    args: *const EgfxVal,
    nargs: usize,
    idx: usize,
) -> Option<&'a [f32]> {
    if args.is_null() || idx >= nargs {
        return None;
    }
    let v = &*args.add(idx);
    if v.kind == EGFX_VAL_FLOAT_ARRAY {
        if v.as_val.f32s.len == 0 || v.as_val.f32s.ptr.is_null() {
            Some(&[])
        } else {
            Some(std::slice::from_raw_parts(
                v.as_val.f32s.ptr,
                v.as_val.f32s.len,
            ))
        }
    } else {
        None
    }
}

pub unsafe fn arg_as_bytes<'a>(
    args: *const EgfxVal,
    nargs: usize,
    idx: usize,
) -> Option<&'a [u8]> {
    if args.is_null() || idx >= nargs {
        return None;
    }
    let v = &*args.add(idx);
    match v.kind {
        EGFX_VAL_BYTES if !v.as_val.bytes.ptr.is_null() => {
            Some(std::slice::from_raw_parts(v.as_val.bytes.ptr, v.as_val.bytes.len))
        }
        EGFX_VAL_STRING if !v.as_val.s.ptr.is_null() => {
            Some(std::slice::from_raw_parts(v.as_val.s.ptr as *const u8, v.as_val.s.len))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_arg_extractors_and_err_truncation() {
        let s = b"hello\0";
        let f32s = [1.5f32, -2.5, 3.0];
        let raw = [0xAAu8, 0xBB, 0xCC];
        let args = [
            EgfxVal {
                kind: EGFX_VAL_STRING,
                owned: false,
                as_val: EgfxValUnion {
                    s: EgfxStrSlice {
                        ptr: s.as_ptr() as *const c_char,
                        len: 5,
                    },
                },
            },
            EgfxVal {
                kind: EGFX_VAL_INT,
                owned: false,
                as_val: EgfxValUnion { i: 42 },
            },
            EgfxVal {
                kind: EGFX_VAL_DOUBLE,
                owned: false,
                as_val: EgfxValUnion { d: 2.5 },
            },
            EgfxVal {
                kind: EGFX_VAL_BOOL,
                owned: false,
                as_val: EgfxValUnion { b: false },
            },
            EgfxVal {
                kind: EGFX_VAL_FLOAT_ARRAY,
                owned: false,
                as_val: EgfxValUnion {
                    f32s: EgfxF32Slice {
                        ptr: f32s.as_ptr(),
                        len: f32s.len(),
                    },
                },
            },
            EgfxVal {
                kind: EGFX_VAL_BYTES,
                owned: false,
                as_val: EgfxValUnion {
                    bytes: EgfxByteSlice {
                        ptr: raw.as_ptr(),
                        len: raw.len(),
                    },
                },
            },
        ];

        unsafe {
            assert_eq!(arg_as_str(args.as_ptr(), args.len(), 0), Some("hello"));
            assert_eq!(arg_as_f64(args.as_ptr(), args.len(), 1), Some(42.0));
            assert_eq!(arg_as_f64(args.as_ptr(), args.len(), 2), Some(2.5));
            assert_eq!(arg_as_bool(args.as_ptr(), args.len(), 3), Some(false));
            assert_eq!(arg_as_bool(args.as_ptr(), args.len(), 1), Some(true));
            assert_eq!(arg_as_f32_slice(args.as_ptr(), args.len(), 4), Some(&f32s[..]));
            assert_eq!(arg_as_bytes(args.as_ptr(), args.len(), 5), Some(&raw[..]));
            assert_eq!(arg_as_str(args.as_ptr(), args.len(), 99), None);
            assert_eq!(arg_as_f64(std::ptr::null(), 1, 0), None);

            let mut buf = [0i8; 6];
            write_err(buf.as_mut_ptr(), buf.len(), "overflow message");
            let cstr = std::ffi::CStr::from_ptr(buf.as_ptr()).to_str().unwrap();
            assert_eq!(cstr, "overf");
            write_err(std::ptr::null_mut(), 16, "ignored");
        }
    }
}
