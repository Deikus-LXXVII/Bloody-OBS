use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

pub mod abi {
    use std::ffi::c_void;
    use std::mem::{align_of, offset_of, size_of};

    pub const BH_ABI_VERSION: u32 = 1;
    pub const BH_ENGINE_SERVO: u32 = 2;
    pub const BH_SURFACE_IOSURFACE: u32 = 1;
    pub const BH_SURFACE_DXGI_NT_HANDLE: u32 = 3;
    pub const BH_IMAGE_RGBA8: u32 = 0;
    pub const BH_IMAGE_BGRA8: u32 = 1;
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
    pub const SURFACE_FLAG_FLIP_Y: u32 = 2;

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
#[cfg_attr(feature = "servo-live", allow(dead_code))]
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
        #[cfg(feature = "servo-live")]
        fn CFRetain(object: CfRef) -> CfRef;
    }

    #[link(name = "IOSurface", kind = "framework")]
    extern "C" {
        static kIOSurfaceWidth: CfRef;
        static kIOSurfaceHeight: CfRef;
        static kIOSurfaceBytesPerElement: CfRef;
        static kIOSurfacePixelFormat: CfRef;
        fn IOSurfaceCreate(properties: CfRef) -> IoSurfaceRef;
        fn IOSurfaceGetID(surface: IoSurfaceRef) -> u32;
        fn IOSurfaceIsInUse(surface: IoSurfaceRef) -> u8;
        fn IOSurfaceLock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceUnlock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceGetBaseAddress(surface: IoSurfaceRef) -> *mut c_void;
        fn IOSurfaceGetBytesPerRow(surface: IoSurfaceRef) -> usize;
    }

    pub struct SharedSurface {
        raw: IoSurfaceRef,
        width: u32,
        height: u32,
        flags: u32,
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
                let properties = if values.iter().any(|value| value.is_null()) {
                    ptr::null()
                } else {
                    CFDictionaryCreate(
                        ptr::null(),
                        keys.as_ptr(),
                        values.as_ptr(),
                        keys.len() as isize,
                        &raw const kCFTypeDictionaryKeyCallBacks,
                        &raw const kCFTypeDictionaryValueCallBacks,
                    )
                };
                let raw = if properties.is_null() {
                    ptr::null_mut()
                } else {
                    IOSurfaceCreate(properties)
                };
                for object in values.into_iter().chain([properties]) {
                    if !object.is_null() {
                        CFRelease(object);
                    }
                }
                (!raw.is_null()).then_some(Self {
                    raw,
                    width,
                    height,
                    flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA,
                })
            }
        }

        #[cfg(feature = "servo-live")]
        pub unsafe fn sharing_gl_target(raw: IoSurfaceRef, width: u32, height: u32) -> Self {
            CFRetain(raw);
            Self {
                raw,
                width,
                height,
                flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA | crate::abi::SURFACE_FLAG_FLIP_Y,
            }
        }

        pub fn in_use(&self) -> bool {
            unsafe { IOSurfaceIsInUse(self.raw) != 0 }
        }

        pub fn write(&self, paint: impl FnOnce(&mut [u8], usize)) -> bool {
            let Some(_locked) = LockedSurface::acquire(self.raw) else {
                return false;
            };
            let stride = unsafe { IOSurfaceGetBytesPerRow(self.raw) };
            let base = unsafe { IOSurfaceGetBaseAddress(self.raw) }.cast::<u8>();
            let row_fits = (self.width as usize)
                .checked_mul(BYTES_PER_PIXEL)
                .is_some_and(|row_bytes| stride >= row_bytes);
            if base.is_null() || !row_fits {
                return false;
            }
            let pixels =
                unsafe { std::slice::from_raw_parts_mut(base, stride * self.height as usize) };
            paint(pixels, stride);
            true
        }

        pub fn descriptor(&self) -> BhSurface {
            BhSurface {
                kind: BH_SURFACE_IOSURFACE,
                format: SURFACE_FORMAT_BGRA8,
                handle: u64::from(unsafe { IOSurfaceGetID(self.raw) }),
                w: self.width,
                h: self.height,
                flags: self.flags,
                reserved: 0,
            }
        }
    }

    impl Drop for SharedSurface {
        fn drop(&mut self) {
            unsafe { CFRelease(self.raw) }
        }
    }

    struct LockedSurface(IoSurfaceRef);

    impl LockedSurface {
        fn acquire(surface: IoSurfaceRef) -> Option<Self> {
            let status = unsafe { IOSurfaceLock(surface, 0, ptr::null_mut()) };
            (status == 0).then(|| Self(surface))
        }
    }

    impl Drop for LockedSurface {
        fn drop(&mut self) {
            unsafe { IOSurfaceUnlock(self.0, 0, ptr::null_mut()) };
        }
    }
}

#[cfg(all(target_os = "windows", feature = "servo-live"))]
mod surface {
    pub use crate::servo_live::dxgi::SharedSurface;
}

#[cfg(not(any(
    target_os = "macos",
    all(target_os = "windows", feature = "servo-live")
)))]
mod surface {
    use crate::abi::BhSurface;

    pub enum SharedSurface {}

    impl SharedSurface {
        pub fn create(_width: u32, _height: u32) -> Option<Self> {
            None
        }

        pub fn in_use(&self) -> bool {
            match *self {}
        }

        #[cfg(not(feature = "servo-live"))]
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

    const SURFACE_RING_ROTATION: usize = if cfg!(target_os = "windows") { 4 } else { 3 };
    const SURFACE_RING_CAPACITY: usize = 4;
    const NANOSECONDS_PER_SECOND: u64 = 1_000_000_000;

    pub struct FramePacer {
        period_ns: u64,
        next_due_ns: Option<u64>,
    }

    impl FramePacer {
        pub fn new(frames_per_second: u32) -> Self {
            Self {
                period_ns: NANOSECONDS_PER_SECOND / u64::from(frames_per_second),
                next_due_ns: None,
            }
        }

        pub fn reset(&mut self) {
            self.next_due_ns = None;
        }

        pub fn is_due(&mut self, target_ns: u64) -> bool {
            let due = self.next_due_ns.unwrap_or(target_ns);
            if target_ns.saturating_add(self.period_ns / 8) < due {
                return false;
            }
            let following = due.saturating_add(self.period_ns);
            self.next_due_ns = Some(if following <= target_ns {
                target_ns.saturating_add(self.period_ns)
            } else {
                following
            });
            true
        }
    }

    pub struct SurfaceRing {
        width: u32,
        height: u32,
        rotation: usize,
        surfaces: Vec<Arc<SharedSurface>>,
        cursor: usize,
        latest: Option<usize>,
    }

    impl SurfaceRing {
        #[cfg_attr(all(feature = "servo-live", target_os = "macos"), allow(dead_code))]
        pub fn new(width: u32, height: u32) -> Self {
            Self::with_rotation(width, height, SURFACE_RING_ROTATION)
        }

        #[cfg(all(target_os = "macos", any(test, feature = "servo-live")))]
        pub fn reusing_idle_surfaces(width: u32, height: u32) -> Self {
            Self::with_rotation(width, height, 1)
        }

        fn with_rotation(width: u32, height: u32, rotation: usize) -> Self {
            Self {
                width,
                height,
                rotation,
                surfaces: Vec::new(),
                cursor: 0,
                latest: None,
            }
        }

        #[cfg_attr(feature = "servo-live", allow(dead_code))]
        pub fn publish(
            &mut self,
            write: impl FnOnce(&SharedSurface) -> bool,
        ) -> Option<Arc<SharedSurface>> {
            let surface = self.claim(SharedSurface::create)?;
            if !write(&surface) {
                return None;
            }
            self.commit(&surface);
            Some(surface)
        }

        pub fn claim(
            &mut self,
            allocate: impl FnOnce(u32, u32) -> Option<SharedSurface>,
        ) -> Option<Arc<SharedSurface>> {
            let allocated = self.surfaces.len();
            if allocated >= self.rotation {
                let idle = (0..allocated)
                    .map(|offset| (self.cursor + offset) % allocated)
                    .find(|&slot| self.is_idle(slot));
                if let Some(slot) = idle {
                    return Some(Arc::clone(&self.surfaces[slot]));
                }
                if allocated >= SURFACE_RING_CAPACITY {
                    return None;
                }
            }
            let surface = Arc::new(allocate(self.width, self.height)?);
            self.surfaces.push(Arc::clone(&surface));
            Some(surface)
        }

        pub fn commit(&mut self, published: &Arc<SharedSurface>) {
            self.latest = self
                .surfaces
                .iter()
                .position(|surface| Arc::ptr_eq(surface, published));
            self.cursor = self.latest.map_or(self.cursor, |slot| slot + 1);
        }

        #[cfg(feature = "servo-live")]
        pub fn latest(&self) -> Option<&Arc<SharedSurface>> {
            self.surfaces.get(self.latest?)
        }

        #[cfg(any(all(test, target_os = "macos"), feature = "servo-live"))]
        pub fn evict(&mut self, unusable: &Arc<SharedSurface>) {
            let Some(evicted) = self
                .surfaces
                .iter()
                .position(|surface| Arc::ptr_eq(surface, unusable))
            else {
                return;
            };
            self.surfaces.remove(evicted);
            let shifted = |slot: usize| if slot > evicted { slot - 1 } else { slot };
            self.latest = self.latest.filter(|&slot| slot != evicted).map(shifted);
            self.cursor = shifted(self.cursor);
        }

        pub fn release(&mut self) {
            self.surfaces.clear();
            self.cursor = 0;
            self.latest = None;
        }

        fn is_idle(&self, slot: usize) -> bool {
            let surface = &self.surfaces[slot];
            self.latest != Some(slot) && Arc::strong_count(surface) == 1 && !surface.in_use()
        }
    }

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
        ProbeAlpha,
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
                abi::WEB_CMD_PROBE_ALPHA => Some(Self::ProbeAlpha),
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
            detail: Vec<u8>,
        },
        Frame {
            surface: Arc<SharedSurface>,
            pts_ns: u64,
        },
        #[cfg_attr(feature = "servo-live", allow(dead_code))]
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

    pub trait Backend: Send + Sync {
        fn create_view(&self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>>;
    }
}

#[cfg(not(feature = "servo-live"))]
mod deterministic {
    use crate::abi::{self, BhInput};
    use crate::backend::{
        Backend, BrowserView, Command, Emission, FramePacer, InputKind, SurfaceRing, ViewSpec,
    };
    use crate::surface::SharedSurface;
    use std::sync::Arc;

    pub const CRASH_URL_PREFIX: &str = "bloody:crash-after/";
    pub const TONE_URL: &str = "bloody:tone";
    const AUDIO_RATE: u32 = 48_000;
    const AUDIO_CHANNELS: u32 = 2;
    const TONE_PERIOD_FRAMES: u64 = 96;
    const TONE_AMPLITUDE: f32 = 0.1;
    const BAND_ALPHA: u8 = 128;
    const POINTER_SIZE: usize = 8;

    pub struct DeterministicBackend;

    impl Backend for DeterministicBackend {
        fn create_view(&self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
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
                surfaces: SurfaceRing::new(spec.width, spec.height),
                painted_frames: 0,
                audio_frames: 0,
                pacer: FramePacer::new(spec.frames_per_second),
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
        surfaces: SurfaceRing,
        painted_frames: u64,
        audio_frames: u64,
        pacer: FramePacer,
        pending_states: Vec<u32>,
    }

    impl DeterministicView {
        fn begin_load(&mut self) {
            self.crashed = false;
            self.scripts.clear();
            self.painted_frames = 0;
            self.pacer.reset();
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

        fn paint_next_surface(&mut self) -> Option<Arc<SharedSurface>> {
            let scene = Scene {
                width: self.width as usize,
                height: self.height as usize,
                frame: self.painted_frames,
                tint: self.fingerprint().to_le_bytes(),
                pointer: self.pointer,
            };
            self.surfaces
                .publish(|surface| surface.write(|pixels, stride| scene.paint(pixels, stride)))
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
                Command::ProbeAlpha => return false,
                Command::SetCss(css) => css.clone_into(&mut self.css),
                Command::EvaluateScript(script) => self.scripts.push(script.to_owned()),
                Command::SetMuted(muted) => self.muted = muted,
                Command::SetSuspended(suspended) => {
                    if suspended != self.suspended {
                        self.suspended = suspended;
                        self.pacer.reset();
                        if suspended {
                            self.surfaces.release();
                        }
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
                detail: self.url.clone().into_bytes(),
            }));
            if self.crashed {
                return false;
            }
            if self.suspended || !self.pacer.is_due(target_ns) {
                return true;
            }
            if self
                .crash_limit()
                .is_some_and(|limit| self.painted_frames >= limit)
            {
                self.crashed = true;
                self.surfaces.release();
                outbox.push(Emission::State {
                    code: abi::WEB_STATE_CRASHED,
                    detail: self.url.clone().into_bytes(),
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

#[cfg(any(test, feature = "servo-live"))]
mod page_state;

#[cfg(feature = "servo-live")]
mod servo_live;

#[cfg(not(feature = "servo-live"))]
fn selected_backend() -> Arc<dyn backend::Backend> {
    Arc::new(deterministic::DeterministicBackend)
}

#[cfg(feature = "servo-live")]
fn selected_backend() -> Arc<dyn backend::Backend> {
    Arc::new(servo_live::ServoBackend::start())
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
    views: HashMap<u64, Box<dyn BrowserView>>,
    backend: Arc<dyn Backend>,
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
        open_outside_engine_lock(&spec)
    })
}

fn open_outside_engine_lock(spec: &ViewSpec<'_>) -> u64 {
    let Some(backend) = engine_slot()
        .as_ref()
        .map(|engine| Arc::clone(&engine.backend))
    else {
        return 0;
    };
    let Some(view) = backend.create_view(spec) else {
        return 0;
    };
    let mut slot = engine_slot();
    let Some(engine) = slot
        .as_mut()
        .filter(|engine| Arc::ptr_eq(&engine.backend, &backend))
    else {
        drop(slot);
        drop(view);
        return 0;
    };
    engine.last_view += 1;
    engine.views.insert(engine.last_view, view);
    engine.last_view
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
            views: HashMap::new(),
            backend: selected_backend(),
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
                format!("BH_SURFACE_DXGI_NT_HANDLE == {BH_SURFACE_DXGI_NT_HANDLE}"),
                format!("BH_IMAGE_RGBA8 == {BH_IMAGE_RGBA8}"),
                format!("BH_IMAGE_BGRA8 == {BH_IMAGE_BGRA8}"),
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

#[cfg(test)]
mod test_harness;

#[cfg(all(test, not(feature = "servo-live")))]
mod engine_tests {
    use crate::abi::*;
    use crate::backend::{Backend, BrowserView, Command, Emission, InputKind, ViewSpec};
    use crate::deterministic::DeterministicBackend;
    #[cfg(target_os = "macos")]
    use crate::test_harness::{CapturedFrame, TICK_NS};
    use crate::test_harness::{Harness, ENGINE_IN_USE};
    use crate::{bh_web_engine_entry, engine_slot};
    use std::mem::MaybeUninit;
    use std::sync::mpsc::{self, Receiver, Sender};
    use std::sync::{Arc, Mutex, PoisonError};
    use std::time::Duration;

    const WIDTH: u32 = 128;
    const HEIGHT: u32 = 64;
    const GATED_URL: &str = "https://gated.test/";
    const DEADLOCK_PATIENCE: Duration = Duration::from_secs(10);

    struct GatedBackend {
        entered: Sender<()>,
        release: Mutex<Receiver<()>>,
        dropped: Sender<&'static str>,
    }

    impl Backend for GatedBackend {
        fn create_view(&self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
            if spec.url == GATED_URL {
                self.entered.send(()).ok()?;
                self.release.lock().ok()?.recv().ok()?;
            }
            let inner = DeterministicBackend.create_view(spec)?;
            Some(Box::new(TrackedView {
                inner,
                dropped: self.dropped.clone(),
            }))
        }
    }

    impl Drop for GatedBackend {
        fn drop(&mut self) {
            let _ = self.dropped.send("backend");
        }
    }

    struct TrackedView {
        inner: Box<dyn BrowserView>,
        dropped: Sender<&'static str>,
    }

    impl BrowserView for TrackedView {
        fn apply(&mut self, command: Command<'_>) -> bool {
            self.inner.apply(command)
        }

        fn forward(&mut self, kind: InputKind, event: &BhInput) -> bool {
            self.inner.forward(kind, event)
        }

        fn tick(&mut self, target_ns: u64, outbox: &mut Vec<Emission>) -> bool {
            self.inner.tick(target_ns, outbox)
        }
    }

    impl Drop for TrackedView {
        fn drop(&mut self) {
            let _ = self.dropped.send("view");
        }
    }

    struct OpenGate {
        entered: Receiver<()>,
        release: Sender<()>,
        dropped: Receiver<&'static str>,
    }

    impl OpenGate {
        fn install() -> Self {
            let (entered_sender, entered) = mpsc::channel();
            let (release, release_receiver) = mpsc::channel();
            let (dropped_sender, dropped) = mpsc::channel();
            engine_slot().as_mut().expect("running engine").backend = Arc::new(GatedBackend {
                entered: entered_sender,
                release: Mutex::new(release_receiver),
                dropped: dropped_sender,
            });
            Self {
                entered,
                release,
                dropped,
            }
        }

        fn begin_open(&self, harness: &Harness) -> std::thread::JoinHandle<u64> {
            let open = harness.engine.open.expect("open");
            let opening = std::thread::spawn(move || {
                let desc = description(60);
                unsafe { open(&desc, GATED_URL.as_ptr(), GATED_URL.len()) }
            });
            self.entered
                .recv_timeout(DEADLOCK_PATIENCE)
                .expect("open reaches the backend");
            opening
        }

        fn drops(&self) -> Vec<&'static str> {
            self.dropped.try_iter().collect()
        }
    }

    fn start_replacement_engine() -> BhWebEngine {
        let host = BhWebHost {
            abi: BH_ABI_VERSION,
            reserved: 0,
            ctx: std::ptr::null_mut(),
            frame: None,
            audio: None,
            event: None,
            now_ns: None,
        };
        let mut engine = MaybeUninit::<BhWebEngine>::uninit();
        assert_eq!(bh_web_engine_entry(&host, engine.as_mut_ptr()), 1);
        unsafe { engine.assume_init() }
    }

    #[cfg(target_os = "macos")]
    struct ConsumerHold(*mut std::ffi::c_void);

    #[cfg(target_os = "macos")]
    mod consumer {
        use std::ffi::c_void;

        #[link(name = "CoreFoundation", kind = "framework")]
        extern "C" {
            pub fn CFRelease(object: *const c_void);
        }

        #[link(name = "IOSurface", kind = "framework")]
        extern "C" {
            pub fn IOSurfaceLookup(id: u32) -> *mut c_void;
            pub fn IOSurfaceIncrementUseCount(surface: *mut c_void);
            pub fn IOSurfaceDecrementUseCount(surface: *mut c_void);
        }
    }

    #[cfg(target_os = "macos")]
    impl ConsumerHold {
        fn new(handle: u64) -> Self {
            let surface = unsafe { consumer::IOSurfaceLookup(handle as u32) };
            assert!(!surface.is_null(), "surface id does not resolve");
            unsafe { consumer::IOSurfaceIncrementUseCount(surface) };
            Self(surface)
        }
    }

    #[cfg(target_os = "macos")]
    impl Drop for ConsumerHold {
        fn drop(&mut self) {
            unsafe {
                consumer::IOSurfaceDecrementUseCount(self.0);
                consumer::CFRelease(self.0);
            }
        }
    }

    fn description(fps: u32) -> BhWebDesc {
        crate::test_harness::description(WIDTH, HEIGHT, fps)
    }

    fn start() -> Harness {
        Harness::start(WIDTH, HEIGHT)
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
        let harness = start();
        let engine = &harness.engine;
        assert_eq!(engine.abi, BH_ABI_VERSION);
        assert_eq!(engine.engine, BH_ENGINE_SERVO);
        assert!(engine.open.is_some() && engine.command.is_some() && engine.input.is_some());
        assert!(engine.tick.is_some() && engine.close.is_some() && engine.shutdown.is_some());
    }

    #[test]
    fn open_rejects_invalid_descriptions_and_urls() {
        let harness = start();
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
        let mut harness = start();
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
        let mut harness = start();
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
        let mut harness = start();
        let view = harness.open("https://example.test/", 30);
        for _ in 0..60 {
            assert_eq!(harness.tick(view), 1);
        }
        assert_eq!(harness.log().frames.len(), 30);
    }

    #[test]
    fn navigate_and_reload_restart_the_load_cycle() {
        let mut harness = start();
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
        let harness = start();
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
        let mut harness = start();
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
        let mut harness = start();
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
        let mut harness = start();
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
        let mut harness = start();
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
    fn a_slow_open_does_not_block_ticks_on_other_views() {
        let mut harness = start();
        let ready = harness.open("https://ready.test/", 60);
        let gate = OpenGate::install();
        let opening = gate.begin_open(&harness);
        let tick = harness.engine.tick.expect("tick");
        let (ticked, tick_result) = mpsc::channel();
        let ticker = std::thread::spawn(move || ticked.send(unsafe { tick(ready, 0) }));
        assert_eq!(tick_result.recv_timeout(DEADLOCK_PATIENCE), Ok(1));
        gate.release.send(()).expect("opener waits");
        let opened = opening.join().expect("opener");
        ticker.join().expect("ticker").expect("tick result");
        assert_ne!(opened, 0);
        assert_eq!(harness.tick(opened), 1);
    }

    #[test]
    fn a_view_finishing_after_shutdown_is_closed_before_its_backend() {
        let harness = start();
        let gate = OpenGate::install();
        let opening = gate.begin_open(&harness);
        unsafe { harness.engine.shutdown.expect("shutdown")() }
        gate.release.send(()).expect("opener waits");
        assert_eq!(opening.join().expect("opener"), 0);
        assert_eq!(gate.drops(), ["view", "backend"]);
    }

    #[test]
    fn a_view_finishing_after_engine_replacement_is_discarded() {
        let harness = start();
        let gate = OpenGate::install();
        let opening = gate.begin_open(&harness);
        let replacement = start_replacement_engine();
        gate.release.send(()).expect("opener waits");
        assert_eq!(opening.join().expect("opener"), 0);
        assert_eq!(gate.drops(), ["view", "backend"]);
        let url = b"https://next.test/";
        let desc = description(60);
        let open = replacement.open.expect("open");
        assert_ne!(unsafe { open(&desc, url.as_ptr(), url.len()) }, 0);
    }

    #[test]
    fn shutdown_closes_views_before_the_backend() {
        let harness = start();
        let gate = OpenGate::install();
        harness.open("https://one.test/", 60);
        unsafe { harness.engine.shutdown.expect("shutdown")() }
        assert_eq!(gate.drops(), ["view", "backend"]);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn surfaces_held_by_the_consumer_are_not_overwritten() {
        let mut ring = crate::backend::SurfaceRing::new(WIDTH, HEIGHT);
        let mut publish = || {
            ring.publish(|_| true)
                .map(|surface| surface.descriptor().handle)
        };
        let first = publish().expect("first surface");
        let first_held = ConsumerHold::new(first);
        let second = publish().expect("second surface");
        let third = publish().expect("third surface");
        for _ in 0..6 {
            let reused = publish().expect("a free surface");
            assert!(reused == second || reused == third);
        }
        let second_held = ConsumerHold::new(second);
        let third_held = ConsumerHold::new(third);
        let spare = publish().expect("a fourth surface");
        assert!(![first, second, third].contains(&spare));
        assert_eq!(publish(), None);
        drop(second_held);
        assert_eq!(publish(), Some(second));
        drop((first_held, third_held));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_ring_can_reuse_an_idle_surface_before_growing() {
        let mut ring = crate::backend::SurfaceRing::reusing_idle_surfaces(WIDTH, HEIGHT);
        let mut publish = || {
            ring.publish(|_| true)
                .map(|surface| surface.descriptor().handle)
        };
        let first = publish().expect("first surface");
        let second = publish().expect("second surface");
        assert_ne!(first, second);
        for _ in 0..3 {
            assert_eq!(publish(), Some(first));
            assert_eq!(publish(), Some(second));
        }
        let first_held = ConsumerHold::new(first);
        let third = publish().expect("third surface");
        assert!(![first, second].contains(&third));
        let second_held = ConsumerHold::new(second);
        let fourth = publish().expect("fourth surface");
        assert!(![first, second, third].contains(&fourth));
        let third_held = ConsumerHold::new(third);
        assert_eq!(publish(), None);
        drop(first_held);
        assert_eq!(publish(), Some(first));
        drop((second_held, third_held));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn evicting_a_surface_keeps_the_latest_one_protected() {
        use crate::surface::SharedSurface;

        let mut ring = crate::backend::SurfaceRing::new(WIDTH, HEIGHT);
        let [first, second, third] =
            [0; 3].map(|_| ring.publish(|_| true).expect("surface").descriptor().handle);
        let unusable = ring.claim(SharedSurface::create).expect("idle surface");
        assert_eq!(unusable.descriptor().handle, first);
        ring.evict(&unusable);
        ring.evict(&unusable);
        let mut publish = || ring.publish(|_| true).expect("surface").descriptor().handle;
        let replacement = publish();
        assert!(![first, second, third].contains(&replacement));
        assert_eq!(
            [publish(), publish(), publish()],
            [second, third, replacement]
        );
        drop(unusable);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn suspended_and_crashed_views_free_their_surfaces() {
        use crate::test_harness::surface_is_alive;

        let mut harness = start();
        let suspended = harness.open("https://example.test/", 60);
        let url = format!("{}3", crate::deterministic::CRASH_URL_PREFIX);
        let crashing = harness.open(&url, 60);
        for _ in 0..3 {
            harness.tick(suspended);
            harness.tick(crashing);
        }
        let handles = |harness: &Harness| -> Vec<u64> {
            let log = harness.log();
            log.frames
                .iter()
                .map(|frame| frame.surface.handle)
                .collect()
        };
        let published = handles(&harness);
        assert_eq!(published.len(), 6);
        assert!(published.iter().all(|handle| surface_is_alive(*handle)));
        assert_eq!(harness.command(suspended, WEB_CMD_SET_SUSPENDED, &[1]), 1);
        assert_eq!(harness.tick(crashing), 0);
        let started = std::time::Instant::now();
        while published.iter().any(|handle| surface_is_alive(*handle)) {
            assert!(started.elapsed() < DEADLOCK_PATIENCE, "surfaces leaked");
            std::thread::yield_now();
        }
        assert_eq!(harness.command(suspended, WEB_CMD_SET_SUSPENDED, &[0]), 1);
        assert_eq!(harness.command(crashing, WEB_CMD_RELOAD, b""), 1);
        harness.tick(suspended);
        harness.tick(crashing);
        assert_eq!(handles(&harness).len(), 8);
    }

    #[test]
    fn closed_views_and_shut_down_engines_stay_silent() {
        let mut harness = start();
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
        let mut harness = start();
        let view = harness.open("https://example.test/", 60);
        harness.log().close_on_frame = harness.engine.close;
        assert_eq!(harness.tick(view), 1);
        assert_eq!(harness.tick(view), 0);
        assert_eq!(harness.log().frames.len(), 1);
    }
}
