#![cfg_attr(feature = "servo-live", allow(dead_code))]

use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Mutex, MutexGuard, PoisonError};

pub mod abi {
    use std::ffi::c_void;
    use std::mem::{align_of, offset_of, size_of};

    pub const BH_ABI_VERSION: u32 = 1;
    pub const BH_ENGINE_SERVO: u32 = 2;
    pub const BH_SURFACE_IOSURFACE: u32 = 1;
    pub const BH_EV_WEB_STATE: u32 = 5;

    pub const WEB_STATE_LOADING: u32 = 1;
    pub const WEB_STATE_READY: u32 = 2;
    pub const WEB_STATE_FAILED: u32 = 3;
    pub const WEB_STATE_CRASHED: u32 = 4;
    pub const WEB_STATE_SUSPENDED: u32 = 5;
    pub const WEB_STATE_MESSAGE: u32 = 6;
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
        pub open: Option<
            unsafe extern "C" fn(desc: *const BhWebDesc, url: *const u8, url_len: usize) -> u64,
        >,
        pub command:
            Option<unsafe extern "C" fn(view: u64, op: u32, arg: *const u8, len: usize) -> u32>,
        pub input: Option<unsafe extern "C" fn(view: u64, event: *const BhInput) -> u32>,
        pub tick: Option<unsafe extern "C" fn(view: u64, target_ns: u64) -> u32>,
        pub close: Option<unsafe extern "C" fn(view: u64)>,
        pub shutdown: Option<unsafe extern "C" fn()>,
    }

    const _: () = assert!(size_of::<BhWebDesc>() == 24 && align_of::<BhWebDesc>() == 4);
    const _: () = assert!(offset_of!(BhWebDesc, engine) == 0);
    const _: () = assert!(offset_of!(BhWebDesc, w) == 4);
    const _: () = assert!(offset_of!(BhWebDesc, h) == 8);
    const _: () = assert!(offset_of!(BhWebDesc, fps) == 12);
    const _: () = assert!(offset_of!(BhWebDesc, flags) == 16);
    const _: () = assert!(offset_of!(BhWebDesc, reserved) == 20);

    const _: () = assert!(size_of::<BhInput>() == 32 && align_of::<BhInput>() == 4);
    const _: () = assert!(offset_of!(BhInput, kind) == 0);
    const _: () = assert!(offset_of!(BhInput, mods) == 4);
    const _: () = assert!(offset_of!(BhInput, x) == 8);
    const _: () = assert!(offset_of!(BhInput, y) == 12);
    const _: () = assert!(offset_of!(BhInput, dx) == 16);
    const _: () = assert!(offset_of!(BhInput, dy) == 20);
    const _: () = assert!(offset_of!(BhInput, key) == 24);
    const _: () = assert!(offset_of!(BhInput, text_utf32) == 28);

    const _: () = assert!(size_of::<BhSurface>() == 32 && align_of::<BhSurface>() == 8);
    const _: () = assert!(offset_of!(BhSurface, kind) == 0);
    const _: () = assert!(offset_of!(BhSurface, format) == 4);
    const _: () = assert!(offset_of!(BhSurface, handle) == 8);
    const _: () = assert!(offset_of!(BhSurface, w) == 16);
    const _: () = assert!(offset_of!(BhSurface, h) == 20);
    const _: () = assert!(offset_of!(BhSurface, flags) == 24);
    const _: () = assert!(offset_of!(BhSurface, reserved) == 28);

    const _: () = assert!(size_of::<BhWebHost>() == 48 && align_of::<BhWebHost>() == 8);
    const _: () = assert!(offset_of!(BhWebHost, abi) == 0);
    const _: () = assert!(offset_of!(BhWebHost, reserved) == 4);
    const _: () = assert!(offset_of!(BhWebHost, ctx) == 8);
    const _: () = assert!(offset_of!(BhWebHost, frame) == 16);
    const _: () = assert!(offset_of!(BhWebHost, audio) == 24);
    const _: () = assert!(offset_of!(BhWebHost, event) == 32);
    const _: () = assert!(offset_of!(BhWebHost, now_ns) == 40);

    const _: () = assert!(size_of::<BhWebEngine>() == 56 && align_of::<BhWebEngine>() == 8);
    const _: () = assert!(offset_of!(BhWebEngine, abi) == 0);
    const _: () = assert!(offset_of!(BhWebEngine, engine) == 4);
    const _: () = assert!(offset_of!(BhWebEngine, open) == 8);
    const _: () = assert!(offset_of!(BhWebEngine, command) == 16);
    const _: () = assert!(offset_of!(BhWebEngine, input) == 24);
    const _: () = assert!(offset_of!(BhWebEngine, tick) == 32);
    const _: () = assert!(offset_of!(BhWebEngine, close) == 40);
    const _: () = assert!(offset_of!(BhWebEngine, shutdown) == 48);
}

#[cfg(target_os = "macos")]
mod surface {
    use crate::abi::{
        BhSurface, BH_SURFACE_IOSURFACE, SURFACE_FLAG_PREMULTIPLIED_ALPHA, SURFACE_FORMAT_BGRA8,
    };
    use std::ffi::c_void;
    use std::ptr;

    type CfRef = *const c_void;
    type IoSurfaceRef = *mut c_void;

    const CF_NUMBER_SINT32: isize = 3;
    const BYTES_PER_PIXEL: usize = 4;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: u8;
        static kCFTypeDictionaryValueCallBacks: u8;
        fn CFNumberCreate(allocator: CfRef, kind: isize, value: *const c_void) -> CfRef;
        fn CFDictionaryCreate(
            allocator: CfRef,
            keys: *const CfRef,
            values: *const CfRef,
            count: isize,
            key_callbacks: *const u8,
            value_callbacks: *const u8,
        ) -> CfRef;
        fn CFRelease(object: CfRef);
    }

    #[link(name = "IOSurface", kind = "framework")]
    extern "C" {
        static kIOSurfaceWidth: CfRef;
        static kIOSurfaceHeight: CfRef;
        static kIOSurfaceBytesPerElement: CfRef;
        static kIOSurfacePixelFormat: CfRef;
        fn IOSurfaceCreate(properties: CfRef) -> IoSurfaceRef;
        fn IOSurfaceGetID(surface: IoSurfaceRef) -> u32;
        fn IOSurfaceLock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceUnlock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceGetBaseAddress(surface: IoSurfaceRef) -> *mut c_void;
        fn IOSurfaceGetBytesPerRow(surface: IoSurfaceRef) -> usize;
    }

    pub struct SharedSurface {
        raw: IoSurfaceRef,
        width: u32,
        height: u32,
    }

    unsafe impl Send for SharedSurface {}
    unsafe impl Sync for SharedSurface {}

    impl SharedSurface {
        pub fn create(width: u32, height: u32) -> Option<Self> {
            let numbers = [
                width as i32,
                height as i32,
                BYTES_PER_PIXEL as i32,
                SURFACE_FORMAT_BGRA8 as i32,
            ];
            unsafe {
                let keys = [
                    kIOSurfaceWidth,
                    kIOSurfaceHeight,
                    kIOSurfaceBytesPerElement,
                    kIOSurfacePixelFormat,
                ];
                let values = numbers.map(|number| {
                    CFNumberCreate(ptr::null(), CF_NUMBER_SINT32, ptr::from_ref(&number).cast())
                });
                let properties = CFDictionaryCreate(
                    ptr::null(),
                    keys.as_ptr(),
                    values.as_ptr(),
                    keys.len() as isize,
                    &raw const kCFTypeDictionaryKeyCallBacks,
                    &raw const kCFTypeDictionaryValueCallBacks,
                );
                let raw = IOSurfaceCreate(properties);
                CFRelease(properties);
                for value in values {
                    CFRelease(value);
                }
                (!raw.is_null()).then_some(Self { raw, width, height })
            }
        }

        pub fn write(&self, paint: impl FnOnce(&mut [u8], usize)) -> bool {
            unsafe {
                if IOSurfaceLock(self.raw, 0, ptr::null_mut()) != 0 {
                    return false;
                }
                let stride = IOSurfaceGetBytesPerRow(self.raw);
                let pixels = std::slice::from_raw_parts_mut(
                    IOSurfaceGetBaseAddress(self.raw).cast::<u8>(),
                    stride * self.height as usize,
                );
                paint(pixels, stride);
                IOSurfaceUnlock(self.raw, 0, ptr::null_mut()) == 0
            }
        }

        pub fn descriptor(&self) -> BhSurface {
            BhSurface {
                kind: BH_SURFACE_IOSURFACE,
                format: SURFACE_FORMAT_BGRA8,
                handle: u64::from(unsafe { IOSurfaceGetID(self.raw) }),
                w: self.width,
                h: self.height,
                flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA,
                reserved: 0,
            }
        }
    }

    impl Drop for SharedSurface {
        fn drop(&mut self) {
            unsafe { CFRelease(self.raw) }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod surface {
    use crate::abi::BhSurface;

    pub enum SharedSurface {}

    impl SharedSurface {
        pub fn create(_width: u32, _height: u32) -> Option<Self> {
            None
        }

        pub fn write(&self, _paint: impl FnOnce(&mut [u8], usize)) -> bool {
            match *self {}
        }

        pub fn descriptor(&self) -> BhSurface {
            match *self {}
        }
    }
}

mod backend {
    use crate::abi::{self, BhInput};
    use crate::surface::SharedSurface;
    use std::sync::Arc;

    pub struct ViewSpec<'url> {
        pub width: u32,
        pub height: u32,
        pub frames_per_second: u32,
        pub url: &'url str,
    }

    pub enum Command<'arg> {
        Reload,
        Navigate(&'arg str),
        SetCss(&'arg str),
        EvaluateScript(&'arg str),
        SetMuted(bool),
        SetSuspended(bool),
    }

    impl<'arg> Command<'arg> {
        pub fn parse(op: u32, argument: &'arg [u8]) -> Option<Self> {
            let text = || std::str::from_utf8(argument).ok();
            let switch = || match argument {
                [0] => Some(false),
                [1] => Some(true),
                _ => None,
            };
            match op {
                abi::WEB_CMD_RELOAD => Some(Self::Reload),
                abi::WEB_CMD_NAVIGATE => text().filter(|url| !url.is_empty()).map(Self::Navigate),
                abi::WEB_CMD_SET_CSS => text().map(Self::SetCss),
                abi::WEB_CMD_EVAL_JS => text().map(Self::EvaluateScript),
                abi::WEB_CMD_SET_MUTED => switch().map(Self::SetMuted),
                abi::WEB_CMD_SET_SUSPENDED => switch().map(Self::SetSuspended),
                _ => None,
            }
        }
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    pub enum InputKind {
        PointerMove,
        PointerDown,
        PointerUp,
        Wheel,
        KeyDown,
        KeyUp,
        Text,
    }

    impl InputKind {
        pub fn parse(event: &BhInput) -> Option<Self> {
            match event.kind {
                abi::WEB_INPUT_MOVE => Some(Self::PointerMove),
                abi::WEB_INPUT_DOWN => Some(Self::PointerDown),
                abi::WEB_INPUT_UP => Some(Self::PointerUp),
                abi::WEB_INPUT_WHEEL => Some(Self::Wheel),
                abi::WEB_INPUT_KEY_DOWN => Some(Self::KeyDown),
                abi::WEB_INPUT_KEY_UP => Some(Self::KeyUp),
                abi::WEB_INPUT_CHAR => Some(Self::Text),
                _ => None,
            }
        }
    }

    pub enum Emission {
        State {
            code: u32,
            detail: String,
        },
        Frame {
            surface: Arc<SharedSurface>,
            pts_ns: u64,
        },
        Audio {
            samples: Vec<f32>,
            channels: u32,
            rate: u32,
            pts_ns: u64,
        },
    }

    pub trait BrowserView: Send {
        fn apply(&mut self, command: Command<'_>) -> bool;
        fn forward(&mut self, kind: InputKind, event: &BhInput) -> bool;
        fn tick(&mut self, target_ns: u64, outbox: &mut Vec<Emission>) -> bool;
    }

    pub trait Backend: Send {
        fn create_view(&mut self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>>;
    }
}

#[cfg(not(feature = "servo-live"))]
mod deterministic {
    use crate::abi::{self, BhInput};
    use crate::backend::{Backend, BrowserView, Command, Emission, InputKind, ViewSpec};
    use crate::surface::SharedSurface;
    use std::sync::Arc;

    pub const CRASH_URL_PREFIX: &str = "bloody:crash-after/";
    pub const TONE_URL: &str = "bloody:tone";
    const SURFACE_RING_LENGTH: usize = 3;
    const NANOSECONDS_PER_SECOND: u64 = 1_000_000_000;
    const AUDIO_RATE: u32 = 48_000;
    const AUDIO_CHANNELS: u32 = 2;
    const TONE_PERIOD_FRAMES: u64 = 96;
    const TONE_AMPLITUDE: f32 = 0.1;
    const BAND_ALPHA: u8 = 128;
    const POINTER_SIZE: usize = 8;

    pub struct DeterministicBackend;

    impl Backend for DeterministicBackend {
        fn create_view(&mut self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
            let mut view = DeterministicView {
                width: spec.width,
                height: spec.height,
                frames_per_second: spec.frames_per_second,
                url: spec.url.to_owned(),
                css: String::new(),
                scripts: Vec::new(),
                muted: false,
                suspended: false,
                crashed: false,
                pointer: None,
                surfaces: Vec::new(),
                painted_frames: 0,
                audio_frames: 0,
                next_due_ns: None,
                pending_states: Vec::new(),
            };
            view.begin_load();
            Some(Box::new(view))
        }
    }

    #[derive(Clone, Copy)]
    struct Pointer {
        x: f32,
        y: f32,
        pressed: bool,
    }

    struct DeterministicView {
        width: u32,
        height: u32,
        frames_per_second: u32,
        url: String,
        css: String,
        scripts: Vec<String>,
        muted: bool,
        suspended: bool,
        crashed: bool,
        pointer: Option<Pointer>,
        surfaces: Vec<Arc<SharedSurface>>,
        painted_frames: u64,
        audio_frames: u64,
        next_due_ns: Option<u64>,
        pending_states: Vec<u32>,
    }

    impl DeterministicView {
        fn begin_load(&mut self) {
            self.crashed = false;
            self.scripts.clear();
            self.painted_frames = 0;
            self.next_due_ns = None;
            self.pending_states
                .extend([abi::WEB_STATE_LOADING, abi::WEB_STATE_READY]);
        }

        fn crash_limit(&self) -> Option<u64> {
            self.url.strip_prefix(CRASH_URL_PREFIX)?.parse().ok()
        }

        fn fingerprint(&self) -> u64 {
            let parts = [self.url.as_str(), self.css.as_str()]
                .into_iter()
                .chain(self.scripts.iter().map(String::as_str));
            parts.fold(0xcbf2_9ce4_8422_2325, |hash, part| {
                part.bytes().chain([0]).fold(hash, |running, byte| {
                    (running ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
                })
            })
        }

        fn frame_is_due(&mut self, target_ns: u64) -> bool {
            let period = NANOSECONDS_PER_SECOND / u64::from(self.frames_per_second);
            let due = self.next_due_ns.unwrap_or(target_ns);
            if target_ns.saturating_add(period / 8) < due {
                return false;
            }
            let following = due.saturating_add(period);
            self.next_due_ns = Some(if following <= target_ns {
                target_ns.saturating_add(period)
            } else {
                following
            });
            true
        }

        fn paint_next_surface(&mut self) -> Option<Arc<SharedSurface>> {
            let slot = (self.painted_frames % SURFACE_RING_LENGTH as u64) as usize;
            if slot == self.surfaces.len() {
                self.surfaces
                    .push(Arc::new(SharedSurface::create(self.width, self.height)?));
            }
            let surface = Arc::clone(self.surfaces.get(slot)?);
            let scene = Scene {
                width: self.width as usize,
                height: self.height as usize,
                frame: self.painted_frames,
                tint: self.fingerprint().to_le_bytes(),
                pointer: self.pointer,
            };
            surface
                .write(|pixels, stride| scene.paint(pixels, stride))
                .then_some(surface)
        }

        fn tone(&mut self, pts_ns: u64) -> Emission {
            let frames = u64::from(AUDIO_RATE / self.frames_per_second);
            let mut samples = Vec::with_capacity((frames * u64::from(AUDIO_CHANNELS)) as usize);
            for offset in 0..frames {
                let phase = (self.audio_frames + offset) % TONE_PERIOD_FRAMES;
                let ramp = phase as f32 / TONE_PERIOD_FRAMES as f32;
                let value = TONE_AMPLITUDE * (1.0 - 4.0 * (ramp - 0.5).abs());
                samples.extend([value; AUDIO_CHANNELS as usize]);
            }
            self.audio_frames += frames;
            Emission::Audio {
                samples,
                channels: AUDIO_CHANNELS,
                rate: AUDIO_RATE,
                pts_ns,
            }
        }
    }

    struct Scene {
        width: usize,
        height: usize,
        frame: u64,
        tint: [u8; 8],
        pointer: Option<Pointer>,
    }

    impl Scene {
        fn paint(&self, pixels: &mut [u8], stride: usize) {
            pixels.fill(0);
            let band_width = (self.width / 8).max(1);
            let step = (self.width / 120).max(1) as u64;
            let start = (self.frame.wrapping_mul(step) % self.width as u64) as usize;
            let [blue, green, red, ..] = self.tint.map(|channel| channel / 2);
            for row in pixels.chunks_exact_mut(stride).take(self.height) {
                for offset in 0..band_width {
                    let column = (start + offset) % self.width;
                    row[column * 4..column * 4 + 4]
                        .copy_from_slice(&[blue, green, red, BAND_ALPHA]);
                }
            }
            if let Some(pointer) = self.pointer {
                self.paint_pointer(pixels, stride, pointer);
            }
        }

        fn paint_pointer(&self, pixels: &mut [u8], stride: usize, pointer: Pointer) {
            let shade = if pointer.pressed { 0 } else { u8::MAX };
            let left = (pointer.x.max(0.0) as usize).min(self.width);
            let top = (pointer.y.max(0.0) as usize).min(self.height);
            let right = left.saturating_add(POINTER_SIZE).min(self.width);
            let bottom = top.saturating_add(POINTER_SIZE).min(self.height);
            for row in pixels.chunks_exact_mut(stride).take(bottom).skip(top) {
                for pixel in row[left * 4..right * 4].chunks_exact_mut(4) {
                    pixel.copy_from_slice(&[shade, shade, shade, u8::MAX]);
                }
            }
        }
    }

    impl BrowserView for DeterministicView {
        fn apply(&mut self, command: Command<'_>) -> bool {
            match command {
                Command::Reload => self.begin_load(),
                Command::Navigate(url) => {
                    url.clone_into(&mut self.url);
                    self.begin_load();
                }
                _ if self.crashed => return false,
                Command::SetCss(css) => css.clone_into(&mut self.css),
                Command::EvaluateScript(script) => self.scripts.push(script.to_owned()),
                Command::SetMuted(muted) => self.muted = muted,
                Command::SetSuspended(suspended) => {
                    if suspended != self.suspended {
                        self.suspended = suspended;
                        self.next_due_ns = None;
                        self.pending_states.push(if suspended {
                            abi::WEB_STATE_SUSPENDED
                        } else {
                            abi::WEB_STATE_READY
                        });
                    }
                }
            }
            true
        }

        fn forward(&mut self, kind: InputKind, event: &BhInput) -> bool {
            if self.crashed {
                return false;
            }
            let pressed = self.pointer.is_some_and(|pointer| pointer.pressed);
            let moved = |pressed| {
                Some(Pointer {
                    x: event.x,
                    y: event.y,
                    pressed,
                })
            };
            match kind {
                InputKind::PointerMove => self.pointer = moved(pressed),
                InputKind::PointerDown => self.pointer = moved(true),
                InputKind::PointerUp => self.pointer = moved(false),
                InputKind::Wheel | InputKind::KeyDown | InputKind::KeyUp | InputKind::Text => {}
            }
            true
        }

        fn tick(&mut self, target_ns: u64, outbox: &mut Vec<Emission>) -> bool {
            outbox.extend(self.pending_states.drain(..).map(|code| Emission::State {
                code,
                detail: self.url.clone(),
            }));
            if self.crashed {
                return false;
            }
            if self.suspended || !self.frame_is_due(target_ns) {
                return true;
            }
            if self
                .crash_limit()
                .is_some_and(|limit| self.painted_frames >= limit)
            {
                self.crashed = true;
                outbox.push(Emission::State {
                    code: abi::WEB_STATE_CRASHED,
                    detail: self.url.clone(),
                });
                return false;
            }
            if let Some(surface) = self.paint_next_surface() {
                outbox.push(Emission::Frame {
                    surface,
                    pts_ns: target_ns,
                });
            }
            self.painted_frames += 1;
            if self.url == TONE_URL && !self.muted {
                let audio = self.tone(target_ns);
                outbox.push(audio);
            }
            true
        }
    }
}

#[cfg(feature = "servo-live")]
mod servo_live {
    use crate::backend::{Backend, BrowserView, ViewSpec};

    pub struct ServoBackend;

    impl Backend for ServoBackend {
        fn create_view(&mut self, _spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
            None
        }
    }
}

#[cfg(not(feature = "servo-live"))]
fn selected_backend() -> Box<dyn backend::Backend> {
    Box::new(deterministic::DeterministicBackend)
}

#[cfg(feature = "servo-live")]
fn selected_backend() -> Box<dyn backend::Backend> {
    Box::new(servo_live::ServoBackend)
}

use abi::{BhInput, BhWebDesc, BhWebEngine, BhWebHost};
use backend::{Backend, BrowserView, Command, Emission, InputKind, ViewSpec};

const MAXIMUM_DIMENSION: u32 = 16_384;
const DEFAULT_FRAMES_PER_SECOND: u32 = 60;
const MAXIMUM_FRAMES_PER_SECOND: u32 = 240;

#[derive(Clone, Copy)]
struct HostLink(BhWebHost);

unsafe impl Send for HostLink {}

impl HostLink {
    fn deliver(&self, view: u64, emission: Emission) {
        let host = &self.0;
        match emission {
            Emission::State { code, detail } => {
                if let Some(event) = host.event {
                    unsafe {
                        event(
                            host.ctx,
                            view,
                            abi::BH_EV_WEB_STATE,
                            code,
                            detail.as_ptr(),
                            detail.len(),
                        );
                    }
                }
            }
            Emission::Frame { surface, pts_ns } => {
                if let Some(frame) = host.frame {
                    let descriptor = surface.descriptor();
                    unsafe { frame(host.ctx, view, &descriptor, pts_ns) }
                }
            }
            Emission::Audio {
                samples,
                channels,
                rate,
                pts_ns,
            } => {
                if let Some(audio) = host.audio {
                    let frames = samples.len() / channels as usize;
                    unsafe {
                        audio(
                            host.ctx,
                            view,
                            samples.as_ptr(),
                            frames,
                            channels,
                            rate,
                            pts_ns,
                        );
                    }
                }
            }
        }
    }
}

struct Engine {
    host: HostLink,
    backend: Box<dyn Backend>,
    views: HashMap<u64, Box<dyn BrowserView>>,
    last_view: u64,
}

static ENGINE: Mutex<Option<Engine>> = Mutex::new(None);

fn engine_slot() -> MutexGuard<'static, Option<Engine>> {
    ENGINE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn contained<T>(fallback: T, operation: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(operation)).unwrap_or(fallback)
}

fn with_view<T>(view: u64, operation: impl FnOnce(&mut dyn BrowserView) -> T) -> Option<T> {
    let mut slot = engine_slot();
    let found = slot.as_mut()?.views.get_mut(&view)?;
    Some(operation(found.as_mut()))
}

unsafe fn borrowed_bytes<'data>(pointer: *const u8, len: usize) -> Option<&'data [u8]> {
    if len == 0 {
        Some(&[])
    } else if pointer.is_null() || len > isize::MAX as usize {
        None
    } else {
        Some(std::slice::from_raw_parts(pointer, len))
    }
}

unsafe extern "C" fn open_view(desc: *const BhWebDesc, url: *const u8, url_len: usize) -> u64 {
    contained(0, || {
        let Some(desc) = desc.as_ref() else { return 0 };
        let Some(url) =
            borrowed_bytes(url, url_len).and_then(|bytes| std::str::from_utf8(bytes).ok())
        else {
            return 0;
        };
        let size = 1..=MAXIMUM_DIMENSION;
        if desc.engine != abi::BH_ENGINE_SERVO || !size.contains(&desc.w) || !size.contains(&desc.h)
        {
            return 0;
        }
        let spec = ViewSpec {
            width: desc.w,
            height: desc.h,
            frames_per_second: match desc.fps {
                0 => DEFAULT_FRAMES_PER_SECOND,
                requested => requested.min(MAXIMUM_FRAMES_PER_SECOND),
            },
            url,
        };
        let mut slot = engine_slot();
        let Some(engine) = slot.as_mut() else {
            return 0;
        };
        let Some(view) = engine.backend.create_view(&spec) else {
            return 0;
        };
        engine.last_view += 1;
        engine.views.insert(engine.last_view, view);
        engine.last_view
    })
}

unsafe extern "C" fn command_view(view: u64, op: u32, arg: *const u8, len: usize) -> u32 {
    contained(0, || {
        let Some(command) = borrowed_bytes(arg, len).and_then(|bytes| Command::parse(op, bytes))
        else {
            return 0;
        };
        u32::from(with_view(view, |target| target.apply(command)) == Some(true))
    })
}

unsafe extern "C" fn input_view(view: u64, event: *const BhInput) -> u32 {
    contained(0, || {
        let Some(event) = event.as_ref() else {
            return 0;
        };
        let Some(kind) = InputKind::parse(event) else {
            return 0;
        };
        u32::from(with_view(view, |target| target.forward(kind, event)) == Some(true))
    })
}

unsafe extern "C" fn tick_view(view: u64, target_ns: u64) -> u32 {
    contained(0, || {
        let mut outbox = Vec::new();
        let (host, alive) = {
            let mut slot = engine_slot();
            let Some(engine) = slot.as_mut() else {
                return 0;
            };
            let Some(target) = engine.views.get_mut(&view) else {
                return 0;
            };
            (engine.host, target.tick(target_ns, &mut outbox))
        };
        for emission in outbox {
            host.deliver(view, emission);
        }
        u32::from(alive)
    })
}

unsafe extern "C" fn close_view(view: u64) {
    contained((), || {
        let closed = engine_slot()
            .as_mut()
            .and_then(|engine| engine.views.remove(&view));
        drop(closed);
    });
}

unsafe extern "C" fn shutdown_engine() {
    contained((), || {
        let stopped = engine_slot().take();
        drop(stopped);
    });
}

#[allow(clippy::not_unsafe_ptr_arg_deref)]
#[no_mangle]
pub extern "C" fn bh_web_engine_entry(host: *const BhWebHost, out: *mut BhWebEngine) -> u32 {
    contained(0, || {
        let Some(host) = (unsafe { host.as_ref() }) else {
            return 0;
        };
        if host.abi != abi::BH_ABI_VERSION || out.is_null() {
            return 0;
        }
        let replaced = engine_slot().replace(Engine {
            host: HostLink(*host),
            backend: selected_backend(),
            views: HashMap::new(),
            last_view: 0,
        });
        drop(replaced);
        unsafe {
            out.write(BhWebEngine {
                abi: abi::BH_ABI_VERSION,
                engine: abi::BH_ENGINE_SERVO,
                open: Some(open_view),
                command: Some(command_view),
                input: Some(input_view),
                tick: Some(tick_view),
                close: Some(close_view),
                shutdown: Some(shutdown_engine),
            });
        }
        1
    })
}

#[cfg(test)]
mod layout_tests {
    use crate::abi::*;
    use std::collections::BTreeSet;
    use std::mem::{align_of, offset_of, size_of};

    macro_rules! layout {
        ($name:ident: $($field:ident),+) => {{
            let type_name = stringify!($name);
            vec![
                format!("sizeof({type_name}) == {}", size_of::<$name>()),
                format!("_Alignof({type_name}) == {}", align_of::<$name>()),
                $(format!(
                    "offsetof({type_name}, {}) == {}",
                    stringify!($field),
                    offset_of!($name, $field)
                ),)+
            ]
        }};
    }

    fn header_assertions(header: &str, type_name: &str) -> BTreeSet<String> {
        header
            .lines()
            .filter_map(|line| line.strip_prefix("_Static_assert("))
            .filter_map(|line| line.split_once(", \""))
            .map(|(condition, _)| condition.to_owned())
            .filter(|condition| {
                condition.contains(&format!("({type_name})"))
                    || condition.contains(&format!("({type_name},"))
            })
            .collect()
    }

    #[test]
    fn rust_layouts_match_the_generated_type_header() {
        let header = include_str!("../../../include/bloody_host_types.h");
        let layouts = [
            (
                "BhWebDesc",
                layout!(BhWebDesc: engine, w, h, fps, flags, reserved),
            ),
            (
                "BhInput",
                layout!(BhInput: kind, mods, x, y, dx, dy, key, text_utf32),
            ),
            (
                "BhSurface",
                layout!(BhSurface: kind, format, handle, w, h, flags, reserved),
            ),
        ];
        for (type_name, rust) in layouts {
            let expected = header_assertions(header, type_name);
            assert!(!expected.is_empty(), "{type_name} missing from header");
            assert_eq!(rust.into_iter().collect::<BTreeSet<_>>(), expected);
        }
    }

    #[cfg(unix)]
    #[test]
    fn c_compiler_agrees_on_host_structs_and_constants() {
        use std::process::Command;

        let expected: Vec<String> = [
            layout!(BhWebHost: abi, reserved, ctx, frame, audio, event, now_ns),
            layout!(BhWebEngine: abi, engine, open, command, input, tick, close, shutdown),
            vec![
                format!("BH_ABI_VERSION == {BH_ABI_VERSION}"),
                format!("BH_ENGINE_SERVO == {BH_ENGINE_SERVO}"),
                format!("BH_SURFACE_IOSURFACE == {BH_SURFACE_IOSURFACE}"),
                format!("BH_EV_WEB_STATE == {BH_EV_WEB_STATE}"),
                format!("BH_WEB_STATE_LOADING == {WEB_STATE_LOADING}"),
                format!("BH_WEB_STATE_READY == {WEB_STATE_READY}"),
                format!("BH_WEB_STATE_FAILED == {WEB_STATE_FAILED}"),
                format!("BH_WEB_STATE_CRASHED == {WEB_STATE_CRASHED}"),
                format!("BH_WEB_STATE_SUSPENDED == {WEB_STATE_SUSPENDED}"),
                format!("BH_WEB_STATE_MESSAGE == {WEB_STATE_MESSAGE}"),
                format!("BH_WEB_STATE_ALPHA == {WEB_STATE_ALPHA}"),
                format!("BH_WEB_CMD_RELOAD == {WEB_CMD_RELOAD}"),
                format!("BH_WEB_CMD_NAVIGATE == {WEB_CMD_NAVIGATE}"),
                format!("BH_WEB_CMD_SET_CSS == {WEB_CMD_SET_CSS}"),
                format!("BH_WEB_CMD_EVAL_JS == {WEB_CMD_EVAL_JS}"),
                format!("BH_WEB_CMD_SET_MUTED == {WEB_CMD_SET_MUTED}"),
                format!("BH_WEB_CMD_SET_SUSPENDED == {WEB_CMD_SET_SUSPENDED}"),
                format!("BH_WEB_CMD_PROBE_ALPHA == {WEB_CMD_PROBE_ALPHA}"),
                format!("BH_WEB_INPUT_MOVE == {WEB_INPUT_MOVE}"),
                format!("BH_WEB_INPUT_DOWN == {WEB_INPUT_DOWN}"),
                format!("BH_WEB_INPUT_UP == {WEB_INPUT_UP}"),
                format!("BH_WEB_INPUT_WHEEL == {WEB_INPUT_WHEEL}"),
                format!("BH_WEB_INPUT_KEY_DOWN == {WEB_INPUT_KEY_DOWN}"),
                format!("BH_WEB_INPUT_KEY_UP == {WEB_INPUT_KEY_UP}"),
                format!("BH_WEB_INPUT_CHAR == {WEB_INPUT_CHAR}"),
            ],
        ]
        .concat();
        let prints: String = expected
            .iter()
            .map(|entry| {
                let (expression, _) = entry.split_once(" == ").expect("entry shape");
                format!("printf(\"{expression} == %zu\\n\", (size_t)({expression}));\n")
            })
            .collect();
        let source = format!(
            "#include <stdio.h>\n#include \"bloody_host.h\"\nint main(void) {{\n{prints}return 0;\n}}\n"
        );
        let directory =
            std::env::temp_dir().join(format!("bloody-abi-probe-{}", std::process::id()));
        std::fs::create_dir_all(&directory).expect("probe directory");
        let source_path = directory.join("probe.c");
        let binary_path = directory.join("probe");
        std::fs::write(&source_path, source).expect("probe source");
        let compiled = Command::new("cc")
            .arg("-I")
            .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../../include"))
            .arg(&source_path)
            .arg("-o")
            .arg(&binary_path)
            .status();
        let output = Command::new(&binary_path).output();
        std::fs::remove_dir_all(&directory).expect("probe cleanup");
        assert!(compiled.expect("C compiler").success());
        let printed = String::from_utf8(output.expect("probe run").stdout).expect("probe output");
        assert_eq!(printed.lines().collect::<Vec<_>>(), expected);
    }
}

#[cfg(all(test, feature = "servo-live"))]
mod servo_live_tests {
    use crate::abi::*;
    use crate::bh_web_engine_entry;

    #[test]
    fn unbound_servo_backend_refuses_to_open_views() {
        let host = BhWebHost {
            abi: BH_ABI_VERSION,
            reserved: 0,
            ctx: std::ptr::null_mut(),
            frame: None,
            audio: None,
            event: None,
            now_ns: None,
        };
        let mut engine = std::mem::MaybeUninit::<BhWebEngine>::uninit();
        assert_eq!(bh_web_engine_entry(&host, engine.as_mut_ptr()), 1);
        let engine = unsafe { engine.assume_init() };
        let desc = BhWebDesc {
            engine: BH_ENGINE_SERVO,
            w: 64,
            h: 64,
            fps: 60,
            flags: 0,
            reserved: 0,
        };
        let url = b"https://example.test/";
        let open = engine.open.expect("open");
        assert_eq!(unsafe { open(&desc, url.as_ptr(), url.len()) }, 0);
        unsafe { engine.shutdown.expect("shutdown")() }
    }
}

#[cfg(all(test, not(feature = "servo-live")))]
mod engine_tests {
    use crate::abi::*;
    use crate::bh_web_engine_entry;
    use std::ffi::c_void;
    use std::mem::MaybeUninit;
    use std::sync::{Mutex, MutexGuard, PoisonError};

    const TICK_NS: u64 = 16_666_667;
    const WIDTH: u32 = 128;
    const HEIGHT: u32 = 64;

    static ENGINE_IN_USE: Mutex<()> = Mutex::new(());

    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    struct CapturedFrame {
        view: u64,
        surface: BhSurface,
        pts_ns: u64,
        pixels: Vec<u8>,
    }

    #[derive(Default)]
    struct Recording {
        states: Vec<(u64, u32, String)>,
        frames: Vec<CapturedFrame>,
        audio: Vec<(u64, usize, u32, u32, f32)>,
        close_on_frame: Option<unsafe extern "C" fn(u64)>,
    }

    #[cfg(target_os = "macos")]
    fn read_surface(surface: &BhSurface) -> Vec<u8> {
        use std::ffi::c_void;

        #[link(name = "CoreFoundation", kind = "framework")]
        extern "C" {
            fn CFRelease(object: *const c_void);
        }
        #[link(name = "IOSurface", kind = "framework")]
        extern "C" {
            fn IOSurfaceLookup(id: u32) -> *mut c_void;
            fn IOSurfaceLock(surface: *mut c_void, options: u32, seed: *mut u32) -> i32;
            fn IOSurfaceUnlock(surface: *mut c_void, options: u32, seed: *mut u32) -> i32;
            fn IOSurfaceGetBaseAddress(surface: *mut c_void) -> *mut c_void;
            fn IOSurfaceGetBytesPerRow(surface: *mut c_void) -> usize;
        }
        const READ_ONLY: u32 = 1;
        unsafe {
            let found = IOSurfaceLookup(surface.handle as u32);
            assert!(!found.is_null(), "surface id does not resolve");
            assert_eq!(IOSurfaceLock(found, READ_ONLY, std::ptr::null_mut()), 0);
            let stride = IOSurfaceGetBytesPerRow(found);
            let base = IOSurfaceGetBaseAddress(found).cast::<u8>().cast_const();
            let mut pixels = Vec::new();
            for row in 0..surface.h as usize {
                pixels.extend_from_slice(std::slice::from_raw_parts(
                    base.add(row * stride),
                    surface.w as usize * 4,
                ));
            }
            IOSurfaceUnlock(found, READ_ONLY, std::ptr::null_mut());
            CFRelease(found);
            pixels
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn read_surface(_surface: &BhSurface) -> Vec<u8> {
        Vec::new()
    }

    unsafe fn recording<'host>(ctx: *mut c_void) -> MutexGuard<'host, Recording> {
        (*ctx.cast::<Mutex<Recording>>())
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    unsafe extern "C" fn on_frame(
        ctx: *mut c_void,
        view: u64,
        surface: *const BhSurface,
        pts_ns: u64,
    ) {
        let surface = *surface;
        let pixels = read_surface(&surface);
        let close = {
            let mut log = recording(ctx);
            log.frames.push(CapturedFrame {
                view,
                surface,
                pts_ns,
                pixels,
            });
            log.close_on_frame
        };
        if let Some(close) = close {
            close(view);
        }
    }

    unsafe extern "C" fn on_audio(
        ctx: *mut c_void,
        view: u64,
        pcm: *const f32,
        frames: usize,
        channels: u32,
        rate: u32,
        _pts_ns: u64,
    ) {
        let samples = std::slice::from_raw_parts(pcm, frames * channels as usize);
        let peak = samples
            .iter()
            .fold(0.0f32, |peak, value| peak.max(value.abs()));
        recording(ctx)
            .audio
            .push((view, frames, channels, rate, peak));
    }

    unsafe extern "C" fn on_event(
        ctx: *mut c_void,
        view: u64,
        kind: u32,
        code: u32,
        text: *const u8,
        len: usize,
    ) {
        assert_eq!(kind, BH_EV_WEB_STATE);
        let detail = String::from_utf8_lossy(std::slice::from_raw_parts(text, len)).into_owned();
        recording(ctx).states.push((view, code, detail));
    }

    struct Harness {
        engine: BhWebEngine,
        log: Box<Mutex<Recording>>,
        ticks: u64,
        _exclusive: MutexGuard<'static, ()>,
    }

    impl Harness {
        fn start() -> Self {
            let exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
            let log = Box::new(Mutex::new(Recording::default()));
            let host = BhWebHost {
                abi: BH_ABI_VERSION,
                reserved: 0,
                ctx: std::ptr::from_ref::<Mutex<Recording>>(&log)
                    .cast_mut()
                    .cast(),
                frame: Some(on_frame),
                audio: Some(on_audio),
                event: Some(on_event),
                now_ns: None,
            };
            let mut engine = MaybeUninit::<BhWebEngine>::uninit();
            assert_eq!(bh_web_engine_entry(&host, engine.as_mut_ptr()), 1);
            Self {
                engine: unsafe { engine.assume_init() },
                log,
                ticks: 0,
                _exclusive: exclusive,
            }
        }

        fn log(&self) -> MutexGuard<'_, Recording> {
            self.log.lock().unwrap_or_else(PoisonError::into_inner)
        }

        fn open_described(&self, desc: &BhWebDesc, url: &[u8]) -> u64 {
            unsafe { self.engine.open.expect("open")(desc, url.as_ptr(), url.len()) }
        }

        fn open(&self, url: &str, fps: u32) -> u64 {
            let view = self.open_described(&description(fps), url.as_bytes());
            assert_ne!(view, 0);
            view
        }

        fn command(&self, view: u64, op: u32, arg: &[u8]) -> u32 {
            unsafe { self.engine.command.expect("command")(view, op, arg.as_ptr(), arg.len()) }
        }

        fn input(&self, view: u64, kind: u32, x: f32, y: f32) -> u32 {
            let event = BhInput {
                kind,
                mods: 0,
                x,
                y,
                dx: 0.0,
                dy: 0.0,
                key: 0,
                text_utf32: 0,
            };
            unsafe { self.engine.input.expect("input")(view, &event) }
        }

        fn tick(&mut self, view: u64) -> u32 {
            let target = self.ticks * TICK_NS;
            self.ticks += 1;
            unsafe { self.engine.tick.expect("tick")(view, target) }
        }

        fn close(&self, view: u64) {
            unsafe { self.engine.close.expect("close")(view) }
        }

        fn state_codes(&self) -> Vec<u32> {
            self.log().states.iter().map(|state| state.1).collect()
        }
    }

    impl Drop for Harness {
        fn drop(&mut self) {
            unsafe { self.engine.shutdown.expect("shutdown")() }
        }
    }

    fn description(fps: u32) -> BhWebDesc {
        BhWebDesc {
            engine: BH_ENGINE_SERVO,
            w: WIDTH,
            h: HEIGHT,
            fps,
            flags: 0,
            reserved: 0,
        }
    }

    #[cfg(target_os = "macos")]
    fn pixel(frame: &CapturedFrame, column: u32, row: u32) -> [u8; 4] {
        let offset = (row * frame.surface.w + column) as usize * 4;
        frame.pixels[offset..offset + 4]
            .try_into()
            .expect("four channels")
    }

    #[test]
    fn entry_rejects_bad_abi_and_null_pointers() {
        let _exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
        let mut host = BhWebHost {
            abi: BH_ABI_VERSION + 1,
            reserved: 0,
            ctx: std::ptr::null_mut(),
            frame: None,
            audio: None,
            event: None,
            now_ns: None,
        };
        let mut engine = MaybeUninit::<BhWebEngine>::uninit();
        assert_eq!(bh_web_engine_entry(&host, engine.as_mut_ptr()), 0);
        assert_eq!(
            bh_web_engine_entry(std::ptr::null(), engine.as_mut_ptr()),
            0
        );
        host.abi = BH_ABI_VERSION;
        assert_eq!(bh_web_engine_entry(&host, std::ptr::null_mut()), 0);
    }

    #[test]
    fn entry_publishes_a_complete_servo_vtable() {
        let harness = Harness::start();
        let engine = &harness.engine;
        assert_eq!(engine.abi, BH_ABI_VERSION);
        assert_eq!(engine.engine, BH_ENGINE_SERVO);
        assert!(engine.open.is_some() && engine.command.is_some() && engine.input.is_some());
        assert!(engine.tick.is_some() && engine.close.is_some() && engine.shutdown.is_some());
    }

    #[test]
    fn open_rejects_invalid_descriptions_and_urls() {
        let harness = Harness::start();
        let url = b"https://example.test/";
        let valid = description(60);
        let wrong_engine = BhWebDesc { engine: 1, ..valid };
        let empty = BhWebDesc { w: 0, ..valid };
        let oversized = BhWebDesc { h: 16_385, ..valid };
        for desc in [wrong_engine, empty, oversized] {
            assert_eq!(harness.open_described(&desc, url), 0);
        }
        assert_eq!(harness.open_described(&valid, &[0xff, 0xfe]), 0);
        let open = harness.engine.open.expect("open");
        assert_eq!(
            unsafe { open(std::ptr::null(), url.as_ptr(), url.len()) },
            0
        );
        assert_eq!(unsafe { open(&valid, std::ptr::null(), 4) }, 0);
    }

    #[test]
    fn callbacks_arrive_only_from_tick_in_lifecycle_order() {
        let mut harness = Harness::start();
        let view = harness.open("https://example.test/", 60);
        assert!(harness.log().states.is_empty() && harness.log().frames.is_empty());
        assert_eq!(harness.tick(view), 1);
        assert_eq!(harness.state_codes(), [WEB_STATE_LOADING, WEB_STATE_READY]);
        assert!(harness
            .log()
            .states
            .iter()
            .all(|state| state.0 == view && state.2 == "https://example.test/"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn frames_are_readable_animated_transparent_iosurfaces() {
        let mut harness = Harness::start();
        let view = harness.open("https://example.test/", 60);
        for _ in 0..4 {
            harness.tick(view);
        }
        let log = harness.log();
        assert_eq!(log.frames.len(), 4);
        let first = &log.frames[0];
        assert_eq!(first.view, view);
        assert_eq!(first.pts_ns, 0);
        assert_eq!(log.frames[3].pts_ns, 3 * TICK_NS);
        assert_eq!(first.surface.kind, BH_SURFACE_IOSURFACE);
        assert_eq!(first.surface.format, SURFACE_FORMAT_BGRA8);
        assert_eq!(first.surface.flags, SURFACE_FLAG_PREMULTIPLIED_ALPHA);
        assert_eq!((first.surface.w, first.surface.h), (WIDTH, HEIGHT));
        assert_eq!(pixel(first, 0, 0)[3], 128);
        assert_eq!(pixel(first, WIDTH - 1, 0), [0, 0, 0, 0]);
        assert_ne!(log.frames[0].pixels, log.frames[1].pixels);
        assert_eq!(log.frames[0].surface.handle, log.frames[3].surface.handle);
        assert_ne!(log.frames[0].surface.handle, log.frames[1].surface.handle);
        for frame in &log.frames {
            for bgra in frame.pixels.chunks_exact(4) {
                assert!(bgra[..3].iter().all(|channel| *channel <= bgra[3]));
            }
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn frame_rate_follows_the_description() {
        let mut harness = Harness::start();
        let view = harness.open("https://example.test/", 30);
        for _ in 0..60 {
            assert_eq!(harness.tick(view), 1);
        }
        assert_eq!(harness.log().frames.len(), 30);
    }

    #[test]
    fn navigate_and_reload_restart_the_load_cycle() {
        let mut harness = Harness::start();
        let view = harness.open("https://one.test/", 60);
        harness.tick(view);
        assert_eq!(
            harness.command(view, WEB_CMD_NAVIGATE, b"https://two.test/"),
            1
        );
        harness.tick(view);
        assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
        harness.tick(view);
        assert_eq!(
            harness.state_codes(),
            [WEB_STATE_LOADING, WEB_STATE_READY].repeat(3)
        );
        assert_eq!(harness.log().states[5].2, "https://two.test/");
    }

    #[test]
    fn malformed_commands_inputs_and_unknown_views_fail() {
        let harness = Harness::start();
        let view = harness.open("https://example.test/", 60);
        assert_eq!(harness.command(view, 99, b""), 0);
        assert_eq!(harness.command(view, WEB_CMD_NAVIGATE, b""), 0);
        assert_eq!(harness.command(view, WEB_CMD_SET_CSS, &[0xff]), 0);
        assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, b"yes"), 0);
        assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[2]), 0);
        assert_eq!(harness.command(view + 1, WEB_CMD_RELOAD, b""), 0);
        assert_eq!(harness.input(view, 0, 0.0, 0.0), 0);
        assert_eq!(harness.input(view + 1, WEB_INPUT_MOVE, 0.0, 0.0), 0);
        let input = harness.engine.input.expect("input");
        assert_eq!(unsafe { input(view, std::ptr::null()) }, 0);
        for kind in WEB_INPUT_MOVE..=WEB_INPUT_CHAR {
            assert_eq!(harness.input(view, kind, f32::NAN, -5.0), 1);
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn css_scripts_and_pointer_input_change_the_pixels() {
        let mut harness = Harness::start();
        let view = harness.open("https://example.test/", 60);
        harness.tick(view);
        assert_eq!(
            harness.command(view, WEB_CMD_SET_CSS, b"body { color: red }"),
            1
        );
        harness.tick(view);
        assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, b"document.title"), 1);
        harness.tick(view);
        assert_eq!(harness.input(view, WEB_INPUT_DOWN, 100.0, 40.0), 1);
        harness.tick(view);
        assert_eq!(harness.input(view, WEB_INPUT_UP, 100.0, 40.0), 1);
        harness.tick(view);
        let log = harness.log();
        let band_colour = |index: usize| pixel(&log.frames[index], index as u32, 0);
        assert_ne!(band_colour(0), band_colour(1));
        assert_ne!(band_colour(1), band_colour(2));
        assert_eq!(pixel(&log.frames[2], 100, 40), [0, 0, 0, 0]);
        assert_eq!(pixel(&log.frames[3], 100, 40), [0, 0, 0, 255]);
        assert_eq!(pixel(&log.frames[4], 107, 47), [255, 255, 255, 255]);
        assert_eq!(pixel(&log.frames[4], 108, 47), [0, 0, 0, 0]);
    }

    #[test]
    fn suspend_stops_output_until_resumed() {
        let mut harness = Harness::start();
        let view = harness.open(crate::deterministic::TONE_URL, 60);
        harness.tick(view);
        assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
        let frames_before = harness.log().frames.len();
        let audio_before = harness.log().audio.len();
        for _ in 0..3 {
            assert_eq!(harness.tick(view), 1);
        }
        assert_eq!(harness.log().frames.len(), frames_before);
        assert_eq!(harness.log().audio.len(), audio_before);
        assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
        harness.tick(view);
        assert_eq!(harness.log().audio.len(), audio_before + 1);
        assert_eq!(
            harness.state_codes(),
            [
                WEB_STATE_LOADING,
                WEB_STATE_READY,
                WEB_STATE_SUSPENDED,
                WEB_STATE_READY
            ]
        );
    }

    #[test]
    fn mute_silences_the_audio_callback() {
        let mut harness = Harness::start();
        let view = harness.open(crate::deterministic::TONE_URL, 60);
        harness.tick(view);
        {
            let log = harness.log();
            let (source, frames, channels, rate, peak) = log.audio[0];
            assert_eq!((source, frames, channels, rate), (view, 800, 2, 48_000));
            assert!(peak > 0.05 && peak <= 0.1);
        }
        assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[1]), 1);
        harness.tick(view);
        assert_eq!(harness.log().audio.len(), 1);
        assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[0]), 1);
        harness.tick(view);
        assert_eq!(harness.log().audio.len(), 2);
    }

    #[test]
    fn a_crashed_view_reports_once_and_recovers_on_reload() {
        let mut harness = Harness::start();
        let url = format!("{}2", crate::deterministic::CRASH_URL_PREFIX);
        let view = harness.open(&url, 60);
        let healthy = harness.open("https://example.test/", 60);
        assert_eq!((harness.tick(view), harness.tick(view)), (1, 1));
        assert_eq!((harness.tick(view), harness.tick(view)), (0, 0));
        let crashes = |harness: &Harness| {
            harness
                .state_codes()
                .iter()
                .filter(|code| **code == WEB_STATE_CRASHED)
                .count()
        };
        assert_eq!(crashes(&harness), 1);
        assert_eq!(harness.command(view, WEB_CMD_SET_CSS, b""), 0);
        assert_eq!(harness.input(view, WEB_INPUT_MOVE, 1.0, 1.0), 0);
        assert_eq!(harness.tick(healthy), 1);
        assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
        assert_eq!(harness.tick(view), 1);
        assert_eq!(harness.state_codes().last(), Some(&WEB_STATE_READY));
    }

    #[test]
    fn closed_views_and_shut_down_engines_stay_silent() {
        let mut harness = Harness::start();
        let first = harness.open("https://one.test/", 60);
        let second = harness.open("https://two.test/", 60);
        assert_ne!(first, second);
        harness.close(first);
        harness.close(first);
        assert_eq!(harness.tick(first), 0);
        assert!(harness.log().states.is_empty());
        assert_eq!(harness.tick(second), 1);
        unsafe { harness.engine.shutdown.expect("shutdown")() }
        assert_eq!(harness.tick(second), 0);
        assert_eq!(harness.command(second, WEB_CMD_RELOAD, b""), 0);
        assert_eq!(
            harness.open_described(&description(60), b"https://one.test/"),
            0
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_host_may_close_the_view_from_inside_a_callback() {
        let mut harness = Harness::start();
        let view = harness.open("https://example.test/", 60);
        harness.log().close_on_frame = harness.engine.close;
        assert_eq!(harness.tick(view), 1);
        assert_eq!(harness.tick(view), 0);
        assert_eq!(harness.log().frames.len(), 1);
    }
}
