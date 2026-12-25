use std::ffi::c_void;
use std::mem::{align_of, offset_of, size_of};

pub const BH_ABI_VERSION: u32 = 1;
pub const BH_ENGINE_CHROME: u32 = 3;
pub const BH_SURFACE_IOSURFACE: u32 = 1;
pub const BH_EV_WEB_STATE: u32 = 5;

pub const WEB_STATE_LOADING: u32 = 1;
pub const WEB_STATE_READY: u32 = 2;
pub const WEB_STATE_FAILED: u32 = 3;
pub const WEB_STATE_CRASHED: u32 = 4;
pub const WEB_STATE_SUSPENDED: u32 = 5;
pub const WEB_STATE_ALPHA: u32 = 7;

pub const WEB_CMD_RELOAD: u32 = 1;
pub const WEB_CMD_NAVIGATE: u32 = 2;
pub const WEB_CMD_SET_CSS: u32 = 3;
pub const WEB_CMD_EVAL_JS: u32 = 4;
pub const WEB_CMD_SET_MUTED: u32 = 5;
pub const WEB_CMD_SET_SUSPENDED: u32 = 6;
pub const WEB_CMD_PROBE_ALPHA: u32 = 7;

pub const WEB_INPUT_MOVE: u32 = 1;
pub const WEB_INPUT_DOWN: u32 = 2;
pub const WEB_INPUT_UP: u32 = 3;
pub const WEB_INPUT_WHEEL: u32 = 4;
pub const WEB_INPUT_KEY_DOWN: u32 = 5;
pub const WEB_INPUT_KEY_UP: u32 = 6;
pub const WEB_INPUT_CHAR: u32 = 7;

pub const SURFACE_FORMAT_BGRA8: u32 = u32::from_be_bytes(*b"BGRA");
pub const SURFACE_FLAG_PREMULTIPLIED_ALPHA: u32 = 1;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct BhWebDesc {
    pub engine: u32,
    pub w: u32,
    pub h: u32,
    pub fps: u32,
    pub flags: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct BhInput {
    pub kind: u32,
    pub mods: u32,
    pub x: f32,
    pub y: f32,
    pub dx: f32,
    pub dy: f32,
    pub key: u32,
    pub text_utf32: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct BhSurface {
    pub kind: u32,
    pub format: u32,
    pub handle: u64,
    pub w: u32,
    pub h: u32,
    pub flags: u32,
    pub reserved: u32,
}

pub type FrameCallback =
    unsafe extern "C" fn(ctx: *mut c_void, view: u64, surface: *const BhSurface, pts_ns: u64);
pub type AudioCallback = unsafe extern "C" fn(
    ctx: *mut c_void,
    view: u64,
    pcm: *const f32,
    frames: usize,
    channels: u32,
    rate: u32,
    pts_ns: u64,
);
pub type EventCallback = unsafe extern "C" fn(
    ctx: *mut c_void,
    view: u64,
    kind: u32,
    code: u32,
    text: *const u8,
    len: usize,
);
pub type NowCallback = unsafe extern "C" fn() -> u64;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct BhWebHost {
    pub abi: u32,
    pub reserved: u32,
    pub ctx: *mut c_void,
    pub frame: Option<FrameCallback>,
    pub audio: Option<AudioCallback>,
    pub event: Option<EventCallback>,
    pub now_ns: Option<NowCallback>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct BhWebEngine {
    pub abi: u32,
    pub engine: u32,
    pub open:
        Option<unsafe extern "C" fn(desc: *const BhWebDesc, url: *const u8, url_len: usize) -> u64>,
    pub command:
        Option<unsafe extern "C" fn(view: u64, op: u32, arg: *const u8, len: usize) -> u32>,
    pub input: Option<unsafe extern "C" fn(view: u64, event: *const BhInput) -> u32>,
    pub tick: Option<unsafe extern "C" fn(view: u64, target_ns: u64) -> u32>,
    pub close: Option<unsafe extern "C" fn(view: u64)>,
    pub shutdown: Option<unsafe extern "C" fn()>,
}

const _: () = assert!(size_of::<BhWebDesc>() == 24 && align_of::<BhWebDesc>() == 4);
const _: () = assert!(size_of::<BhInput>() == 32 && align_of::<BhInput>() == 4);
const _: () = assert!(size_of::<BhSurface>() == 32 && align_of::<BhSurface>() == 8);
const _: () = assert!(offset_of!(BhSurface, handle) == 8 && offset_of!(BhSurface, flags) == 24);
const _: () = assert!(size_of::<BhWebHost>() == 48 && align_of::<BhWebHost>() == 8);
const _: () = assert!(size_of::<BhWebEngine>() == 56 && align_of::<BhWebEngine>() == 8);
