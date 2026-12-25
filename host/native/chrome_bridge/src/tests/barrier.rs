use super::devtools::FakeBrowser;
use super::harness::ENGINE_IN_USE;
use crate::abi::*;
use std::ffi::c_void;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Barrier, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

const WAIT_LIMIT: Duration = Duration::from_secs(10);
const BLOCKED_PROBE: Duration = Duration::from_millis(300);

type OnEvent = Box<dyn Fn(u64) + Send + Sync>;

unsafe extern "C" fn dispatch(
    ctx: *mut c_void,
    view: u64,
    _kind: u32,
    _code: u32,
    _text: *const u8,
    _len: usize,
) {
    (*ctx.cast::<OnEvent>())(view);
}

struct HookedEngine {
    _exclusive: MutexGuard<'static, ()>,
}

impl HookedEngine {
    fn start(on_event: impl Fn(u64) + Send + Sync + 'static) -> Self {
        let exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
        let hook: &'static OnEvent = Box::leak(Box::new(Box::new(on_event) as OnEvent));
        let host = BhWebHost {
            abi: BH_ABI_VERSION,
            reserved: 0,
            ctx: std::ptr::from_ref(hook).cast_mut().cast(),
            frame: None,
            audio: None,
            event: Some(dispatch),
            now_ns: None,
        };
        let mut engine = std::mem::MaybeUninit::<BhWebEngine>::uninit();
        assert_eq!(crate::bh_web_engine_entry(&host, engine.as_mut_ptr()), 1);
        Self {
            _exclusive: exclusive,
        }
    }

    fn adopt_loaded_view(&self) -> (u64, FakeBrowser) {
        let fake = FakeBrowser::start(|_, _| false);
        let view = fake.open_view();
        fake.wait_for_navigation(1);
        fake.sync();
        let mut slot = crate::engine_slot();
        let engine = slot.as_mut().expect("engine");
        engine.last_view += 1;
        engine.views.insert(engine.last_view, view);
        (engine.last_view, fake)
    }
}

impl Drop for HookedEngine {
    fn drop(&mut self) {
        unsafe { crate::shutdown_engine() };
    }
}

fn in_background<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Receiver<T> {
    let (done, finished) = mpsc::channel();
    thread::spawn(move || done.send(work()));
    finished
}

fn tick_in_background(view: u64) -> Receiver<u32> {
    in_background(move || unsafe { crate::tick_view(view, 0) })
}

#[test]
fn close_and_shutdown_wait_for_callbacks_on_other_threads() {
    let close: fn(u64) = |view| unsafe { crate::close_view(view) };
    let shutdown: fn(u64) = |_| unsafe { crate::shutdown_engine() };
    for stop in [close, shutdown] {
        let (entered, was_entered) = mpsc::channel();
        let (release, released) = mpsc::channel::<()>();
        let released = Mutex::new(released);
        let engine = HookedEngine::start(move |_| {
            let _ignored_after_a_failure = entered.send(());
            let _released_by_drop = released
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .recv_timeout(WAIT_LIMIT);
        });
        let (view, _fake) = engine.adopt_loaded_view();
        let ticked = tick_in_background(view);
        was_entered.recv_timeout(WAIT_LIMIT).expect("callback");
        let stopped = in_background(move || stop(view));
        assert!(
            stopped.recv_timeout(BLOCKED_PROBE).is_err(),
            "returned while a callback was running"
        );
        drop(release);
        stopped.recv_timeout(WAIT_LIMIT).expect("returns");
        ticked.recv_timeout(WAIT_LIMIT).expect("tick returns");
    }
}

#[test]
fn a_callback_may_close_its_own_view_and_hears_nothing_more() {
    let delivered = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&delivered);
    let engine = HookedEngine::start(move |view| {
        counted.fetch_add(1, Ordering::SeqCst);
        unsafe { crate::close_view(view) };
    });
    let (view, _fake) = engine.adopt_loaded_view();
    tick_in_background(view)
        .recv_timeout(WAIT_LIMIT)
        .expect("no deadlock");
    assert_eq!(delivered.load(Ordering::SeqCst), 1);
    assert_eq!(unsafe { crate::tick_view(view, 0) }, 0);
    assert_eq!(delivered.load(Ordering::SeqCst), 1);
}

#[test]
fn callbacks_closing_each_others_views_do_not_deadlock() {
    let both_inside = Barrier::new(2);
    let views = Arc::new(Mutex::new([0u64; 2]));
    let known = Arc::clone(&views);
    let engine = HookedEngine::start(move |view| {
        both_inside.wait();
        let [first, second] = *known.lock().unwrap_or_else(PoisonError::into_inner);
        unsafe { crate::close_view(if view == first { second } else { first }) };
    });
    let (first, _first_fake) = engine.adopt_loaded_view();
    let (second, _second_fake) = engine.adopt_loaded_view();
    *views.lock().unwrap_or_else(PoisonError::into_inner) = [first, second];
    let ticked = [first, second].map(tick_in_background);
    for finished in ticked {
        finished.recv_timeout(WAIT_LIMIT).expect("no deadlock");
    }
}
