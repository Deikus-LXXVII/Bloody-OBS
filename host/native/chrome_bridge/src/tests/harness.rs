use crate::abi::*;
use crate::bh_web_engine_entry;
use crate::process::PROFILE_PREFIX;
use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

pub static ENGINE_IN_USE: Mutex<()> = Mutex::new(());

pub const WIDTH: u32 = 320;
pub const HEIGHT: u32 = 180;

const TICK_NS: u64 = 16_666_667;
const WAIT_LIMIT: Duration = Duration::from_secs(30);
const TICK_PAUSE: Duration = Duration::from_millis(5);

#[derive(Default)]
pub struct Recording {
    pub states: Vec<(u64, u32, Vec<u8>)>,
    pub surface: Option<BhSurface>,
    pub pixels: Vec<u8>,
    pub frames: usize,
}

impl Recording {
    pub fn pixel(&self, column: u32, row: u32) -> [u8; 4] {
        let offset = (row * WIDTH + column) as usize * 4;
        self.pixels
            .get(offset..offset + 4)
            .map_or([1, 2, 3, 4], |bgra| bgra.try_into().expect("four channels"))
    }

    pub fn codes(&self, view: u64) -> Vec<u32> {
        self.states
            .iter()
            .filter(|state| state.0 == view)
            .map(|state| state.1)
            .collect()
    }
}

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

unsafe fn recording<'host>(ctx: *mut c_void) -> MutexGuard<'host, Recording> {
    (*ctx.cast::<Mutex<Recording>>())
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

unsafe extern "C" fn on_frame(ctx: *mut c_void, _view: u64, surface: *const BhSurface, _pts: u64) {
    let surface = *surface;
    let pixels = read_surface(&surface);
    let mut log = recording(ctx);
    log.surface = Some(surface);
    log.pixels = pixels;
    log.frames += 1;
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
    let detail = std::slice::from_raw_parts(text, len).to_vec();
    recording(ctx).states.push((view, code, detail));
}

pub fn description() -> BhWebDesc {
    BhWebDesc {
        engine: BH_ENGINE_CHROME,
        w: WIDTH,
        h: HEIGHT,
        fps: 60,
        flags: 0,
        reserved: 0,
    }
}

pub struct Harness {
    pub engine: BhWebEngine,
    log: Box<Mutex<Recording>>,
    ticks: u64,
    _exclusive: MutexGuard<'static, ()>,
}

impl Harness {
    pub fn start() -> Self {
        let exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
        let log = Box::new(Mutex::new(Recording::default()));
        let host = BhWebHost {
            abi: BH_ABI_VERSION,
            reserved: 0,
            ctx: std::ptr::from_ref::<Mutex<Recording>>(&log)
                .cast_mut()
                .cast(),
            frame: Some(on_frame),
            audio: None,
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

    pub fn log(&self) -> MutexGuard<'_, Recording> {
        self.log.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn open_described(&self, desc: &BhWebDesc, url: &[u8]) -> u64 {
        unsafe { self.engine.open.expect("open")(desc, url.as_ptr(), url.len()) }
    }

    pub fn open(&self, url: &str) -> u64 {
        let view = self.open_described(&description(), url.as_bytes());
        assert_ne!(view, 0, "is a Chromium browser installed?");
        view
    }

    pub fn command(&self, view: u64, op: u32, arg: &[u8]) -> u32 {
        unsafe { self.engine.command.expect("command")(view, op, arg.as_ptr(), arg.len()) }
    }

    pub fn send_input(&self, view: u64, event: BhInput) -> u32 {
        unsafe { self.engine.input.expect("input")(view, &event) }
    }

    pub fn pointer(&self, view: u64, kind: u32, x: f32, y: f32, dy: f32) {
        let event = BhInput {
            kind,
            mods: 0,
            x,
            y,
            dx: 0.0,
            dy,
            key: 0,
            text_utf32: 0,
        };
        assert_eq!(self.send_input(view, event), 1);
    }

    pub fn key(&self, view: u64, kind: u32, key: u32, text: char) {
        let event = BhInput {
            kind,
            mods: 0,
            x: 0.0,
            y: 0.0,
            dx: 0.0,
            dy: 0.0,
            key,
            text_utf32: u32::from(text),
        };
        assert_eq!(self.send_input(view, event), 1);
    }

    pub fn click(&self, view: u64, x: f32, y: f32) {
        self.pointer(view, WEB_INPUT_MOVE, x, y, 0.0);
        self.pointer(view, WEB_INPUT_DOWN, x, y, 0.0);
        self.pointer(view, WEB_INPUT_UP, x, y, 0.0);
    }

    pub fn tick(&mut self, view: u64) -> u32 {
        self.ticks += 1;
        unsafe { self.engine.tick.expect("tick")(view, self.ticks * TICK_NS) }
    }

    pub fn wait(&mut self, view: u64, what: &str, done: impl Fn(&Recording) -> bool) {
        let deadline = Instant::now() + WAIT_LIMIT;
        loop {
            self.tick(view);
            let log = self.log();
            if done(&log) {
                return;
            }
            assert!(
                Instant::now() < deadline,
                "timed out waiting for {what}; states {:?}, {} frames",
                log.states
                    .iter()
                    .map(|state| (state.1, String::from_utf8_lossy(&state.2)))
                    .collect::<Vec<_>>(),
                log.frames
            );
            drop(log);
            thread::sleep(TICK_PAUSE);
        }
    }

    pub fn wait_pixel(&mut self, view: u64, column: u32, row: u32, expected: [u8; 4]) {
        let deadline = Instant::now() + WAIT_LIMIT;
        loop {
            self.tick(view);
            let seen = self.log().pixel(column, row);
            if seen == expected {
                return;
            }
            assert!(
                Instant::now() < deadline,
                "pixel ({column}, {row}) stayed {seen:?}, expected {expected:?}"
            );
            thread::sleep(TICK_PAUSE);
        }
    }

    pub fn tick_for(&mut self, view: u64, duration: Duration) {
        let until = Instant::now() + duration;
        while Instant::now() < until {
            self.tick(view);
            thread::sleep(TICK_PAUSE);
        }
    }

    pub fn close(&self, view: u64) {
        unsafe { self.engine.close.expect("close")(view) }
    }

    pub fn close_and_reap(&self, view: u64) {
        self.close(view);
        let hub = crate::engine_slot()
            .as_ref()
            .map(|engine| std::sync::Arc::clone(&engine.hub));
        if let Some(hub) = hub {
            hub.await_reaped();
        }
    }

    pub fn shutdown(&self) {
        unsafe { self.engine.shutdown.expect("shutdown")() }
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn profile_prefix() -> String {
    format!("{PROFILE_PREFIX}{}-", std::process::id())
}

pub fn profiles() -> Vec<PathBuf> {
    std::fs::read_dir(std::env::temp_dir())
        .expect("temporary directory")
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(&profile_prefix())
        })
        .map(|entry| entry.path())
        .collect()
}

pub struct RunningProcess {
    pub pid: u32,
    pub group: u32,
    pub command: String,
}

fn process_table() -> Vec<RunningProcess> {
    let listing = Command::new("ps")
        .args(["-axww", "-o", "pid=,pgid=,command="])
        .output()
        .expect("process list");
    String::from_utf8_lossy(&listing.stdout)
        .lines()
        .filter_map(|line| {
            let (pid, rest) = line.trim_start().split_once(' ')?;
            let (group, command) = rest.trim_start().split_once(' ')?;
            Some(RunningProcess {
                pid: pid.parse().ok()?,
                group: group.parse().ok()?,
                command: command.to_owned(),
            })
        })
        .collect()
}

pub fn browser_leaders() -> Vec<RunningProcess> {
    process_table()
        .into_iter()
        .filter(|process| {
            process.command.contains(&profile_prefix()) && process.pid == process.group
        })
        .collect()
}

pub fn assert_nothing_left(groups: &[u32]) {
    let survivors: Vec<String> = process_table()
        .into_iter()
        .filter(|process| {
            process.command.contains(&profile_prefix()) || groups.contains(&process.group)
        })
        .map(|process| format!("{} {}", process.pid, process.command))
        .collect();
    assert!(survivors.is_empty(), "orphan browsers: {survivors:#?}");
    assert_eq!(profiles(), Vec::<PathBuf>::new());
}
