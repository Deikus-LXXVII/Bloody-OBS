use super::devtools::FakeBrowser;
use super::harness::ENGINE_IN_USE;
use crate::abi::*;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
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

#[test]
fn acyclic_callback_chain_waits_until_downstream_view_finishes() {
    let all_inside = Barrier::new(3);
    let views = Arc::new(Mutex::new([0u64; 3]));
    let known = Arc::clone(&views);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let (a_closing, a_is_closing) = mpsc::channel();
    let (a_returned, a_has_returned) = mpsc::channel();
    let (b_closing, b_is_closing) = mpsc::channel();
    let (b_resumed, b_has_resumed) = mpsc::channel();
    let (c_entered, c_has_entered) = mpsc::channel();
    let (release_b, b_released) = mpsc::channel::<()>();
    let (release_c, c_released) = mpsc::channel::<()>();
    let b_released = Mutex::new(b_released);
    let c_released = Mutex::new(c_released);
    let b_finished = Arc::new(AtomicBool::new(false));
    let b_done = Arc::clone(&b_finished);
    let engine = HookedEngine::start(move |view| {
        {
            let mut seen = seen.lock().unwrap_or_else(PoisonError::into_inner);
            if seen.contains(&view) {
                return;
            }
            seen.push(view);
        }
        all_inside.wait();
        let [first, second, third] = *known.lock().unwrap_or_else(PoisonError::into_inner);
        if view == first {
            let _ignored = a_closing.send(());
            unsafe { crate::close_view(second) };
            let _ignored = a_returned.send(());
        } else if view == second {
            let _ignored = b_closing.send(());
            unsafe { crate::close_view(third) };
            let _ignored = b_resumed.send(());
            let _released_by_drop = b_released
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .recv_timeout(WAIT_LIMIT);
            b_done.store(true, Ordering::SeqCst);
        } else {
            let _ignored = c_entered.send(());
            let _released_by_drop = c_released
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .recv_timeout(WAIT_LIMIT);
        }
    });
    let (first, _first_fake) = engine.adopt_loaded_view();
    let (second, _second_fake) = engine.adopt_loaded_view();
    let (third, _third_fake) = engine.adopt_loaded_view();
    *views.lock().unwrap_or_else(PoisonError::into_inner) = [first, second, third];
    let ticked = [first, second, third].map(tick_in_background);
    a_is_closing.recv_timeout(WAIT_LIMIT).expect("a closing");
    b_is_closing.recv_timeout(WAIT_LIMIT).expect("b closing");
    c_has_entered.recv_timeout(WAIT_LIMIT).expect("c entered");
    assert!(
        a_has_returned.recv_timeout(BLOCKED_PROBE).is_err(),
        "a returned while b was waiting on c"
    );
    drop(release_c);
    b_has_resumed.recv_timeout(WAIT_LIMIT).expect("b resumed");
    assert!(
        a_has_returned.recv_timeout(BLOCKED_PROBE).is_err(),
        "a returned before b finished its callback"
    );
    drop(release_b);
    a_has_returned.recv_timeout(WAIT_LIMIT).expect("a returned");
    assert!(b_finished.load(Ordering::SeqCst));
    for finished in ticked {
        finished.recv_timeout(WAIT_LIMIT).expect("tick returns");
    }
}

#[test]
fn three_way_callback_cycle_does_not_deadlock() {
    let all_inside = Barrier::new(3);
    let views = Arc::new(Mutex::new([0u64; 3]));
    let known = Arc::clone(&views);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let engine = HookedEngine::start(move |view| {
        {
            let mut seen = seen.lock().unwrap_or_else(PoisonError::into_inner);
            if seen.contains(&view) {
                return;
            }
            seen.push(view);
        }
        all_inside.wait();
        let [first, second, third] = *known.lock().unwrap_or_else(PoisonError::into_inner);
        let next = if view == first {
            second
        } else if view == second {
            third
        } else {
            first
        };
        unsafe { crate::close_view(next) };
    });
    let (first, _first_fake) = engine.adopt_loaded_view();
    let (second, _second_fake) = engine.adopt_loaded_view();
    let (third, _third_fake) = engine.adopt_loaded_view();
    *views.lock().unwrap_or_else(PoisonError::into_inner) = [first, second, third];
    let ticked = [first, second, third].map(tick_in_background);
    for finished in ticked {
        finished.recv_timeout(WAIT_LIMIT).expect("no deadlock");
    }
}
