use super::devtools::{
    drain_codes, eventually, frame_event, is_real_navigation, FakeBrowser, Received, PAGE_SESSION,
};
use super::harness::{read_surface, ENGINE_IN_USE};
use crate::abi::*;
use crate::browser::BrowserHub;
use crate::view::{Request, View, ViewSpec};
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

const SECOND_SESSION: &str = "session-target-3";
const RED_RGBA: [u8; 4] = [255, 0, 0, 255];
const BLUE_RGBA: [u8; 4] = [0, 0, 255, 255];

fn exclusive() -> MutexGuard<'static, ()> {
    ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn next_pixel(view: &View) -> [u8; 4] {
    let surface = eventually("a frame", || view.drain(&mut Vec::new()).0);
    read_surface(&surface.descriptor())[..4]
        .try_into()
        .expect("four channels")
}

fn launches(fake: &FakeBrowser) -> usize {
    fake.count(|received| received.command("Target.getTargets").is_some())
}

fn disposals(received: &Received, context: &str) -> bool {
    received
        .command("Target.disposeBrowserContext")
        .is_some_and(|command| command["params"]["browserContextId"] == context)
}

fn open_two(fake: &FakeBrowser) -> (View, View) {
    let first = fake.open_view();
    fake.wait_for_navigation(1);
    let second = fake.open_view();
    fake.wait_for_navigation(2);
    (first, second)
}

#[test]
fn views_share_one_browser_in_separate_contexts() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let (first, second) = open_two(&fake);
    assert_eq!(launches(&fake), 1);
    for context in ["context-1", "context-2"] {
        assert_eq!(
            fake.count(|received| {
                received
                    .command("Target.createTarget")
                    .is_some_and(|command| command["params"]["browserContextId"] == context)
            }),
            1
        );
    }
    fake.peer().send(&frame_event(PAGE_SESSION, 1, RED_RGBA));
    fake.peer().send(&frame_event(SECOND_SESSION, 1, BLUE_RGBA));
    assert_eq!(next_pixel(&first), [0, 0, 255, 255]);
    assert_eq!(next_pixel(&second), [255, 0, 0, 255]);

    drop(first);
    fake.wait_for("the first context to be disposed", 1, |received| {
        disposals(received, "context-1")
    });
    fake.peer().send(&frame_event(SECOND_SESSION, 2, RED_RGBA));
    assert_eq!(next_pixel(&second), [0, 0, 255, 255]);
    assert_eq!(
        fake.count(|received| disposals(received, "context-2")),
        0,
        "the open view keeps its context"
    );
    assert!(second.drain(&mut Vec::new()).1);
}

#[test]
fn a_lost_connection_crashes_every_view_and_reloading_shares_a_new_browser() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let (first, second) = open_two(&fake);
    fake.sync_page(PAGE_SESSION);
    fake.sync_page(SECOND_SESSION);
    fake.peer().hang_up();
    for view in [&first, &second] {
        let mut states = Vec::new();
        eventually("a crash", || {
            drain_codes(view, &mut states)
                .contains(&WEB_STATE_CRASHED)
                .then_some(())
        });
        assert_eq!(
            drain_codes(view, &mut states),
            [WEB_STATE_LOADING, WEB_STATE_READY, WEB_STATE_CRASHED]
        );
        assert!(!view.drain(&mut Vec::new()).1);
    }
    assert!(first.request(Request::Reload));
    fake.wait_for_navigation(3);
    assert!(second.request(Request::Reload));
    fake.wait_for_navigation(4);
    assert_eq!(launches(&fake), 2);
    for view in [&first, &second] {
        let mut states = Vec::new();
        eventually("ready again", || {
            drain_codes(view, &mut states)
                .contains(&WEB_STATE_READY)
                .then_some(())
        });
    }
}

#[test]
fn a_crashed_page_leaves_its_neighbours_running() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let (first, second) = open_two(&fake);
    fake.peer()
        .event(PAGE_SESSION, "Inspector.targetCrashed", json!({}));
    let mut states = Vec::new();
    eventually("a crash", || {
        drain_codes(&first, &mut states)
            .contains(&WEB_STATE_CRASHED)
            .then_some(())
    });
    fake.sync_page(SECOND_SESSION);
    assert!(!drain_codes(&second, &mut Vec::new()).contains(&WEB_STATE_CRASHED));
    assert!(first.request(Request::Reload));
    fake.wait_for_navigation(3);
    assert_eq!(launches(&fake), 1);
}

#[test]
fn a_context_created_for_a_closed_view_is_disposed() {
    let _exclusive = exclusive();
    let held: Arc<(Mutex<Option<Value>>, Condvar)> = Arc::default();
    let holder = Arc::clone(&held);
    let fake = FakeBrowser::start(move |_, received| {
        let created = received.command("Target.createBrowserContext");
        let Some(command) = created.filter(|command| command["id"].as_u64() > Some(0)) else {
            return false;
        };
        let mut slot = holder.0.lock().unwrap_or_else(PoisonError::into_inner);
        if slot.is_none() {
            *slot = Some(command.clone());
            holder.1.notify_all();
            return true;
        }
        false
    });
    let abandoned = fake.open_view();
    let command = {
        let slot = held.0.lock().unwrap_or_else(PoisonError::into_inner);
        let (slot, _) = held
            .1
            .wait_timeout_while(slot, Duration::from_secs(10), |slot| slot.is_none())
            .unwrap_or_else(PoisonError::into_inner);
        slot.clone().expect("a context request")
    };
    let _survivor = fake.open_view();
    fake.wait_for_navigation(1);
    drop(abandoned);
    fake.peer()
        .reply(&command, json!({ "browserContextId": "late" }));
    fake.wait_for("the late context to be disposed", 1, |received| {
        disposals(received, "late")
    });
}

#[test]
fn a_view_opened_after_the_last_one_closed_gets_a_new_browser() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let view = fake.open_view();
    fake.wait_for_navigation(1);
    drop(view);
    let next = fake.open_view();
    fake.wait_for_navigation(2);
    assert_eq!(launches(&fake), 2);
    drop(next);
}

#[test]
fn a_failed_launch_is_reported_to_every_waiting_view() {
    let _exclusive = exclusive();
    let script = std::env::temp_dir().join(format!("bobs-failing-browser-{}", std::process::id()));
    std::fs::write(&script, "#!/bin/sh\nsleep 0.3\nexit 3\n").expect("script");
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).expect("mode");
    let hub = Arc::new(BrowserHub::default());
    let views = [(); 2].map(|()| {
        let spec = ViewSpec {
            executable: script.clone(),
            width: 16,
            height: 16,
            frames_per_second: 30,
            url: "about:blank".to_owned(),
        };
        View::open(spec, &hub).expect("view")
    });
    for view in &views {
        let mut states = Vec::new();
        eventually("a failure", || {
            drain_codes(view, &mut states)
                .contains(&WEB_STATE_FAILED)
                .then_some(())
        });
        assert_eq!(
            drain_codes(view, &mut states),
            [WEB_STATE_LOADING, WEB_STATE_FAILED]
        );
    }
    drop(views);
    hub.shutdown();
    std::fs::remove_file(&script).expect("cleanup");
}

#[test]
fn the_calibration_page_is_closed_once_for_all_views() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let _views = open_two(&fake);
    let closes = |received: &Received| {
        received
            .command("Target.closeTarget")
            .is_some_and(|command| command["params"]["targetId"] == "target-1")
    };
    fake.wait_for("the calibration page to close", 1, closes);
    assert_eq!(
        fake.count(|received| received.command("Target.closeTarget").is_some()),
        1
    );
    assert_eq!(
        fake.count(|received| matches!(
            received,
            Received::Command(command)
                if command["method"] == "Page.navigate" && !is_real_navigation(command)
        )),
        1,
        "alpha calibration runs once per browser"
    );
}
