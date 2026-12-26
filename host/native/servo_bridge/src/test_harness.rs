use crate::abi::*;
use crate::bh_web_engine_entry;
use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::sync::{Mutex, MutexGuard, PoisonError};

pub const TICK_NS: u64 = 16_666_667;

pub static ENGINE_IN_USE: Mutex<()> = Mutex::new(());

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub struct CapturedFrame {
    pub view: u64,
    pub surface: BhSurface,
    pub pts_ns: u64,
    pub pixels: Vec<u8>,
}

#[derive(Default)]
pub struct Recording {
    pub states: Vec<(u64, u32, String)>,
    pub payloads: Vec<(u64, u32, Vec<u8>)>,
    pub frames: Vec<CapturedFrame>,
    pub audio: Vec<(u64, usize, u32, u32, f32)>,
    pub close_on_frame: Option<unsafe extern "C" fn(u64)>,
}

#[cfg(target_os = "macos")]
pub fn surface_is_alive(handle: u64) -> bool {
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(object: *const c_void);
    }
    #[link(name = "IOSurface", kind = "framework")]
    extern "C" {
        fn IOSurfaceLookup(id: u32) -> *mut c_void;
    }
    let found = unsafe { IOSurfaceLookup(handle as u32) };
    if !found.is_null() {
        unsafe { CFRelease(found) };
    }
    !found.is_null()
}

#[cfg(target_os = "macos")]
pub fn read_surface(surface: &BhSurface) -> Vec<u8> {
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

#[cfg(all(target_os = "windows", feature = "servo-live"))]
fn read_surface(surface: &BhSurface) -> Vec<u8> {
    crate::servo_live::dxgi::read_shared_texture(surface)
}

#[cfg(not(any(
    target_os = "macos",
    all(target_os = "windows", feature = "servo-live")
)))]
fn read_surface(_surface: &BhSurface) -> Vec<u8> {
    Vec::new()
}

unsafe fn recording<'host>(ctx: *mut c_void) -> MutexGuard<'host, Recording> {
    (*ctx.cast::<Mutex<Recording>>())
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

unsafe extern "C" fn on_frame(ctx: *mut c_void, view: u64, surface: *const BhSurface, pts_ns: u64) {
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
    let bytes = std::slice::from_raw_parts(text, len);
    let mut log = recording(ctx);
    log.states
        .push((view, code, String::from_utf8_lossy(bytes).into_owned()));
    log.payloads.push((view, code, bytes.to_vec()));
}

pub fn description(width: u32, height: u32, fps: u32) -> BhWebDesc {
    BhWebDesc {
        engine: BH_ENGINE_SERVO,
        w: width,
        h: height,
        fps,
        flags: 0,
        reserved: 0,
    }
}

pub struct Harness {
    pub engine: BhWebEngine,
    log: Box<Mutex<Recording>>,
    pub ticks: u64,
    width: u32,
    height: u32,
    _exclusive: MutexGuard<'static, ()>,
}

impl Harness {
    pub fn start(width: u32, height: u32) -> Self {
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
            width,
            height,
            _exclusive: exclusive,
        }
    }

    pub fn log(&self) -> MutexGuard<'_, Recording> {
        self.log.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn open_described(&self, desc: &BhWebDesc, url: &[u8]) -> u64 {
        unsafe { self.engine.open.expect("open")(desc, url.as_ptr(), url.len()) }
    }

    pub fn open(&self, url: &str, fps: u32) -> u64 {
        let desc = description(self.width, self.height, fps);
        let view = self.open_described(&desc, url.as_bytes());
        assert_ne!(view, 0);
        view
    }

    pub fn command(&self, view: u64, op: u32, arg: &[u8]) -> u32 {
        unsafe { self.engine.command.expect("command")(view, op, arg.as_ptr(), arg.len()) }
    }

    pub fn send_input(&self, view: u64, event: BhInput) -> u32 {
        unsafe { self.engine.input.expect("input")(view, &event) }
    }

    pub fn input(&self, view: u64, kind: u32, x: f32, y: f32) -> u32 {
        self.send_input(
            view,
            BhInput {
                kind,
                mods: 0,
                x,
                y,
                dx: 0.0,
                dy: 0.0,
                key: 0,
                text_utf32: 0,
            },
        )
    }

    pub fn tick(&mut self, view: u64) -> u32 {
        let target = self.ticks * TICK_NS;
        self.ticks += 1;
        unsafe { self.engine.tick.expect("tick")(view, target) }
    }

    pub fn close(&self, view: u64) {
        unsafe { self.engine.close.expect("close")(view) }
    }

    pub fn state_codes(&self) -> Vec<u32> {
        self.log().states.iter().map(|state| state.1).collect()
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        unsafe { self.engine.shutdown.expect("shutdown")() }
    }
}
