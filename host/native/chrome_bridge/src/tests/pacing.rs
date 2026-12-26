use super::devtools::{
    drain_codes, eventually, frame_event, FakeBrowser, Received, PAGE_SESSION, SIDE,
};
use super::harness::ENGINE_IN_USE;
use crate::abi::*;
use crate::process::BROWSER_FLAGS;
use crate::surface::{FrameMailbox, SurfaceRing};
use crate::view::{CapturePacer, Request};
use serde_json::json;
use std::ffi::c_void;
use std::sync::{MutexGuard, PoisonError};
use std::time::{Duration, Instant};

const TRANSLUCENT_RGBA: [u8; 4] = [0, 0, 128, 128];

fn exclusive() -> MutexGuard<'static, ()> {
    ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn is_acknowledgement(received: &Received) -> bool {
    received.page_command("Page.screencastFrameAck").is_some()
}

fn starts_every(received: &Received, step: u32) -> bool {
    received
        .page_command("Page.startScreencast")
        .is_some_and(|command| command["params"]["everyNthFrame"] == step)
}

fn surface_exists(handle: u64) -> bool {
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(object: *const c_void);
    }
    #[link(name = "IOSurface", kind = "framework")]
    extern "C" {
        fn IOSurfaceLookup(id: u32) -> *mut c_void;
    }
    unsafe {
        let found = IOSurfaceLookup(handle as u32);
        if found.is_null() {
            return false;
        }
        CFRelease(found);
        true
    }
}

#[test]
fn frames_are_acknowledged_only_when_the_source_rate_consumes_them() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let view = fake.open_paced_view(1);
    fake.wait_for_navigation(1);
    fake.sync();
    let send = |sequence| {
        fake.peer()
            .send(&frame_event(PAGE_SESSION, sequence, TRANSLUCENT_RGBA));
    };
    let started = Instant::now();
    send(1);
    fake.wait_for("the first acknowledgement", 1, is_acknowledgement);
    send(2);
    send(3);
    fake.sync();
    assert_eq!(fake.count(is_acknowledgement), 1);
    fake.wait_for("the held acknowledgements", 3, is_acknowledgement);
    assert!(started.elapsed() >= Duration::from_millis(800));
    drop(view);
}

#[test]
fn sustained_motion_is_thinned_and_resynchronised_when_it_stops() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let _view = fake.open_paced_view(30);
    fake.wait_for_navigation(1);
    fake.sync();
    assert_eq!(fake.count(|received| starts_every(received, 1)), 1);
    for sequence in 1..=10 {
        fake.peer()
            .send(&frame_event(PAGE_SESSION, sequence, TRANSLUCENT_RGBA));
    }
    fake.wait_for("a thinned screencast", 1, |received| {
        starts_every(received, 2)
    });
    fake.wait_for("a full screencast", 2, |received| starts_every(received, 1));
    fake.wait_for("every acknowledgement", 10, is_acknowledgement);
}

#[test]
fn only_motion_schedules_a_resynchronisation() {
    let start = Instant::now();
    let frame = Duration::from_millis(16);
    let mut pacer = CapturePacer::new(30);
    assert!(!pacer.observe_frame(start));
    assert_eq!(pacer.resync_due(), None, "an isolated frame is complete");
    assert!(!pacer.observe_frame(start + Duration::from_secs(1)));
    assert_eq!(pacer.resync_due(), None);

    let thinned = (1..=20)
        .position(|index| pacer.observe_frame(start + Duration::from_secs(1) + frame * index));
    assert_eq!(thinned, Some(6));
    assert_eq!(pacer.every_nth_frame(), 2);
    let due = pacer.resync_due().expect("motion must settle");
    assert!(due > start + Duration::from_secs(1) + frame * 7);

    pacer.reset();
    assert_eq!((pacer.every_nth_frame(), pacer.resync_due()), (1, None));
    assert!(!pacer.observe_frame(due + frame));
    assert_eq!(pacer.resync_due(), None, "the settled frame ends the cycle");
}

#[test]
fn thinning_never_captures_below_the_source_rate() {
    for frames_per_second in 1..=240 {
        let start = Instant::now();
        let mut pacer = CapturePacer::new(frames_per_second);
        for _ in 0..20 {
            pacer.observe_frame(start);
        }
        let captured = 60 / pacer.every_nth_frame();
        assert!(captured >= frames_per_second.min(60), "{frames_per_second}");
        assert!(
            captured < frames_per_second.min(60) * 2,
            "{frames_per_second}"
        );
    }
}

#[test]
fn a_full_rate_source_is_never_thinned() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let _view = fake.open_view();
    fake.wait_for_navigation(1);
    fake.sync();
    for sequence in 1..=20 {
        fake.peer()
            .send(&frame_event(PAGE_SESSION, sequence, TRANSLUCENT_RGBA));
    }
    fake.wait_for("the closing resynchronisation", 2, |received| {
        starts_every(received, 1)
    });
    assert_eq!(
        fake.count(|received| received.page_command("Page.startScreencast").is_some()),
        2
    );
}

#[test]
fn suspending_frees_the_surfaces_and_still_answers_an_alpha_probe() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let view = fake.open_view();
    fake.wait_for_navigation(1);
    fake.sync();
    let show = |sequence| {
        fake.peer()
            .send(&frame_event(PAGE_SESSION, sequence, TRANSLUCENT_RGBA));
        let surface = eventually("a frame", || view.drain(&mut Vec::new()).0);
        surface.descriptor().handle
    };
    let handle = show(1);
    assert!(surface_exists(handle));
    assert!(view.request(Request::SetSuspended(true)));
    eventually("the surface to be freed", || {
        (!surface_exists(handle)).then_some(())
    });
    assert!(view.request(Request::ProbeAlpha));
    assert!(view.request(Request::EvaluateScript("alert()".to_owned())));
    fake.sync();
    assert_eq!(
        fake.count(|received| received
            .page_command("Runtime.evaluate")
            .is_some_and(|command| command["params"]["expression"] == json!("alert()"))),
        1
    );
    let mut states = Vec::new();
    assert_eq!(
        drain_codes(&view, &mut states).last(),
        Some(&WEB_STATE_ALPHA)
    );
    let expected = [0u64.to_ne_bytes(), u64::from(SIDE * SIDE).to_ne_bytes()].concat();
    assert_eq!(states.last().map(|state| &state.detail), Some(&expected));
    assert!(view.request(Request::SetSuspended(false)));
    fake.wait_for("the screencast to restart", 2, |received| {
        received.page_command("Page.startScreencast").is_some()
    });
    fake.sync();
    assert!(surface_exists(show(2)));
}

#[test]
fn the_surface_ring_holds_at_most_four_surfaces() {
    let mut ring = SurfaceRing::new(2, 2);
    let mailbox = FrameMailbox::default();
    let mut held = Vec::new();
    while ring.publish(&mailbox, |target, _| target.fill(0)) {
        held.push(mailbox.take().expect("published surface"));
        assert!(held.len() <= 4);
    }
    assert_eq!(held.len(), 4);
    let freed = held.remove(0).descriptor().handle;
    assert!(ring.publish(&mailbox, |target, _| target.fill(0)));
    let reused = mailbox.take().expect("published surface");
    assert_eq!(reused.descriptor().handle, freed);
}

#[test]
fn every_launch_keeps_the_keychain_away_and_the_browser_lean() {
    for flag in [
        "--use-mock-keychain",
        "--password-store=basic",
        "--disable-extensions",
        "--disable-component-update",
        "--disable-background-networking",
        "--disable-sync",
        "--disable-breakpad",
        "--disable-features=Translate,MediaRouter,OptimizationHints",
    ] {
        assert!(BROWSER_FLAGS.contains(&flag), "{flag}");
    }
}
