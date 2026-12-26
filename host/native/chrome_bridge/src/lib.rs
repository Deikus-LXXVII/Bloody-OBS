pub mod abi;
mod browser;
mod callbacks;
mod cdp;
mod discovery;
mod image;
mod input;
mod process;
mod scripts;
mod surface;
mod view;
mod websocket;

use abi::{BhInput, BhWebDesc, BhWebEngine, BhWebHost};
use browser::BrowserHub;
use callbacks::InFlight;
use input::InputKind;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use surface::SharedSurface;
use view::{Request, State, View, ViewSpec};

const MAXIMUM_DIMENSION: u32 = 16_384;
const DEFAULT_FRAMES_PER_SECOND: u32 = 60;
const MAXIMUM_FRAMES_PER_SECOND: u32 = 240;

#[derive(Clone, Copy)]
struct HostLink(BhWebHost);

unsafe impl Send for HostLink {}

impl HostLink {
    fn deliver_state(&self, view: u64, state: &State) {
        let host = &self.0;
        if let Some(event) = host.event {
            unsafe {
                event(
                    host.ctx,
                    view,
                    abi::BH_EV_WEB_STATE,
                    state.code,
                    state.detail.as_ptr(),
                    state.detail.len(),
                );
            }
        }
    }

    fn deliver_frame(&self, view: u64, surface: &Arc<SharedSurface>, pts_ns: u64) {
        let host = &self.0;
        if let Some(frame) = host.frame {
            let descriptor = surface.descriptor();
            unsafe { frame(host.ctx, view, &descriptor, pts_ns) }
        }
    }
}

struct Engine {
    host: HostLink,
    views: HashMap<u64, View>,
    last_view: u64,
    hub: Arc<BrowserHub>,
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.views.clear();
        self.hub.shutdown();
    }
}

static ENGINE: Mutex<Option<Engine>> = Mutex::new(None);

fn engine_slot() -> MutexGuard<'static, Option<Engine>> {
    ENGINE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn contained<T>(fallback: T, operation: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(operation)).unwrap_or(fallback)
}

fn is_open(view: u64) -> bool {
    engine_slot()
        .as_ref()
        .is_some_and(|engine| engine.views.contains_key(&view))
}

fn request_view(view: u64, request: Request) -> u32 {
    let slot = engine_slot();
    let accepted = slot
        .as_ref()
        .and_then(|engine| engine.views.get(&view))
        .is_some_and(|target| target.request(request));
    u32::from(accepted)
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
        let Some(desc) = (unsafe { desc.as_ref() }) else {
            return 0;
        };
        let Some(url) = (unsafe { borrowed_bytes(url, url_len) })
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .filter(|url| !url.is_empty())
        else {
            return 0;
        };
        let size = 1..=MAXIMUM_DIMENSION;
        if desc.engine != abi::BH_ENGINE_CHROME
            || !size.contains(&desc.w)
            || !size.contains(&desc.h)
            || !surface::SURFACES_SUPPORTED
        {
            return 0;
        }
        let Some(executable) = discovery::find_browser() else {
            eprintln!("bloody_chrome_bridge: no installed Chromium browser was found");
            return 0;
        };
        let spec = ViewSpec {
            executable,
            width: desc.w,
            height: desc.h,
            frames_per_second: match desc.fps {
                0 => DEFAULT_FRAMES_PER_SECOND,
                requested => requested.min(MAXIMUM_FRAMES_PER_SECOND),
            },
            url: url.to_owned(),
        };
        let mut slot = engine_slot();
        let Some(engine) = slot.as_mut() else {
            return 0;
        };
        let Some(view) = View::open(spec, &engine.hub) else {
            return 0;
        };
        engine.last_view += 1;
        engine.views.insert(engine.last_view, view);
        engine.last_view
    })
}

unsafe extern "C" fn command_view(view: u64, op: u32, arg: *const u8, len: usize) -> u32 {
    contained(0, || {
        let Some(request) =
            (unsafe { borrowed_bytes(arg, len) }).and_then(|bytes| Request::parse(op, bytes))
        else {
            return 0;
        };
        request_view(view, request)
    })
}

unsafe extern "C" fn input_view(view: u64, event: *const BhInput) -> u32 {
    contained(0, || {
        let Some(event) = (unsafe { event.as_ref() }) else {
            return 0;
        };
        let Some(kind) = InputKind::parse(event) else {
            return 0;
        };
        request_view(view, Request::Input(kind, *event))
    })
}

unsafe extern "C" fn tick_view(view: u64, target_ns: u64) -> u32 {
    contained(0, || {
        let mut states = Vec::new();
        let (host, frame, alive, _in_flight) = {
            let slot = engine_slot();
            let Some(engine) = slot.as_ref() else {
                return 0;
            };
            let Some(target) = engine.views.get(&view) else {
                return 0;
            };
            let (frame, alive) = target.drain(&mut states);
            let in_flight = (frame.is_some() || !states.is_empty()).then(|| InFlight::begin(view));
            (engine.host, frame, alive, in_flight)
        };
        for state in &states {
            if !is_open(view) {
                break;
            }
            host.deliver_state(view, state);
        }
        if let Some(surface) = frame.filter(|_| is_open(view)) {
            host.deliver_frame(view, &surface, target_ns);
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
        callbacks::wait_until_delivered(Some(view));
    });
}

unsafe extern "C" fn shutdown_engine() {
    contained((), || {
        let stopped = engine_slot().take();
        drop(stopped);
        callbacks::wait_until_delivered(None);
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
            last_view: 0,
            hub: Arc::default(),
        });
        drop(replaced);
        callbacks::wait_until_delivered(None);
        unsafe {
            out.write(BhWebEngine {
                abi: abi::BH_ABI_VERSION,
                engine: abi::BH_ENGINE_CHROME,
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
mod tests;
