use super::devtools::{
    drain_codes, eventually, frame_event, is_real_navigation, FakeBrowser, Peer, Received,
    PAGE_SESSION, PAGE_TARGET,
};
use super::harness::{read_surface, ENGINE_IN_USE};
use crate::abi::*;
use crate::surface::{mapped_rows, SharedSurface};
use crate::view::{Request, State};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

const RED_RGBA: [u8; 4] = [255, 0, 0, 255];
const BLUE_RGBA: [u8; 4] = [0, 0, 255, 255];
const BLUE_BGRA: [u8; 4] = [255, 0, 0, 255];
const NEXT_URL: &str = "http://fake.invalid/next";

fn exclusive() -> MutexGuard<'static, ()> {
    ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn adds_custom_css(command: &Value) -> bool {
    command["method"] == "Page.addScriptToEvaluateOnNewDocument"
        && command["params"]["source"]
            .as_str()
            .is_some_and(|source| source.contains("__bobsCustomCss"))
}

#[test]
fn a_rejected_navigation_reports_failed_instead_of_ready() {
    let _exclusive = exclusive();
    let protocol_error: fn(&Peer, &Value) =
        |peer, command| peer.fail(command, "Cannot navigate to invalid URL");
    let empty_reply: fn(&Peer, &Value) = |peer, command| peer.send(&json!({ "id": command["id"] }));
    for (reject, reason) in [
        (protocol_error, "Cannot navigate to invalid URL"),
        (empty_reply, "DevTools rejected the navigation"),
    ] {
        let fake = FakeBrowser::start(move |peer, received| match received {
            Received::Command(command) if is_real_navigation(command) => {
                reject(peer, command);
                true
            }
            _ => false,
        });
        let view = fake.open_view();
        fake.wait_for_navigation(1);
        fake.sync();
        let mut states: Vec<State> = Vec::new();
        assert_eq!(
            drain_codes(&view, &mut states),
            [WEB_STATE_LOADING, WEB_STATE_FAILED]
        );
        assert_eq!(states[1].detail, reason.as_bytes());
    }
}

#[test]
fn pings_that_arrive_during_setup_are_answered() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|peer, received| {
        if let Received::Command(command) = received {
            match command["method"].as_str() {
                Some("Page.navigate") if !is_real_navigation(command) => {
                    peer.ping(b"awaiting a calibration frame");
                }
                Some("Page.stopScreencast") => peer.ping(b"calibrating"),
                Some("Inspector.enable") => peer.ping(b"preparing"),
                _ => {}
            }
        }
        false
    });
    let _view = fake.open_view();
    fake.wait_for_pong(b"awaiting a calibration frame");
    fake.wait_for_pong(b"calibrating");
    fake.wait_for_pong(b"preparing");
}

#[test]
fn stale_frames_are_released_while_a_call_is_pending() {
    const FRAMES: u32 = 40;
    let _exclusive = exclusive();
    let mut held_call: Option<Value> = None;
    let mut released = 0;
    let fake = FakeBrowser::start(move |peer, received| {
        if let Received::Command(command) = received {
            if adds_custom_css(command) {
                held_call = Some(command.clone());
                for sequence in 1..=FRAMES {
                    let color = if sequence == FRAMES {
                        BLUE_RGBA
                    } else {
                        RED_RGBA
                    };
                    peer.send(&frame_event(PAGE_SESSION, sequence, color));
                }
                return true;
            }
        }
        if received.page_command("Page.screencastFrameAck").is_some() {
            released += 1;
            if released == FRAMES - 1 {
                if let Some(call) = held_call.take() {
                    peer.reply(&call, json!({ "identifier": "css" }));
                }
            }
        }
        false
    });
    let view = fake.open_view();
    fake.wait_for_navigation(1);
    assert!(view.request(Request::SetCss("body{}".to_owned())));
    fake.wait_for(
        "an acknowledgement for every frame",
        FRAMES as usize,
        |received| received.page_command("Page.screencastFrameAck").is_some(),
    );
    let mut states = Vec::new();
    let surface = eventually("the newest frame", || view.drain(&mut states).0);
    assert_eq!(&read_surface(&surface.descriptor())[..4], &BLUE_BGRA);
    fake.sync();
    assert_eq!(
        fake.count(|received| received.page_command("Page.screencastFrameAck").is_some()),
        FRAMES as usize
    );
}

#[test]
fn a_continuous_signal_stream_still_presents_frames() {
    const FRAMES_PER_WRITE: usize = 64;
    let _exclusive = exclusive();
    let stop = Arc::new(AtomicBool::new(false));
    let flood_stop = Arc::clone(&stop);
    let fake = FakeBrowser::start(move |peer, received| match received {
        Received::Command(command) if is_real_navigation(command) => {
            peer.reply(
                command,
                json!({ "frameId": PAGE_TARGET, "loaderId": "loader" }),
            );
            let (peer, stop) = (peer.clone(), Arc::clone(&flood_stop));
            thread::spawn(move || {
                let batch = Peer::encoded(&frame_event(PAGE_SESSION, 1, BLUE_RGBA))
                    .repeat(FRAMES_PER_WRITE);
                let deadline = Instant::now() + Duration::from_secs(20);
                while !stop.load(Ordering::Acquire) && Instant::now() < deadline {
                    if !peer.write(&batch) {
                        break;
                    }
                }
            });
            true
        }
        _ => false,
    });
    let view = fake.open_view();
    let mut states = Vec::new();
    let surface = eventually("a frame during the stream", || view.drain(&mut states).0);
    stop.store(true, Ordering::Release);
    assert_eq!(&read_surface(&surface.descriptor())[..4], &BLUE_BGRA);
    drop(fake);
}

#[test]
fn css_errors_leave_the_browser_running() {
    let _exclusive = exclusive();
    let mut additions = 0;
    let fake = FakeBrowser::start(move |peer, received| {
        let Received::Command(command) = received else {
            return false;
        };
        if command["method"] == "Page.removeScriptToEvaluateOnNewDocument" {
            peer.fail(command, "Script not found");
            return true;
        }
        if adds_custom_css(command) {
            additions += 1;
            if additions == 2 {
                peer.fail(command, "Internal error");
                return true;
            }
        }
        false
    });
    let view = fake.open_view();
    fake.wait_for_navigation(1);
    assert!(view.request(Request::SetCss("a{}".to_owned())));
    assert!(view.request(Request::SetCss("b{}".to_owned())));
    assert!(view.request(Request::Navigate(NEXT_URL.to_owned())));
    fake.wait_for_navigation(2);
    fake.sync();
    let mut states = Vec::new();
    let codes = drain_codes(&view, &mut states);
    assert!(
        !codes.contains(&WEB_STATE_CRASHED) && !codes.contains(&WEB_STATE_FAILED),
        "{codes:?}"
    );
    assert_eq!(codes.last(), Some(&WEB_STATE_READY));
    assert!(view.drain(&mut states).1);
}

#[test]
fn resuming_reports_the_real_load_state() {
    let _exclusive = exclusive();
    let still_loading: fn(&Peer, &Value) = |peer, command| {
        peer.reply(
            command,
            json!({ "frameId": PAGE_TARGET, "loaderId": "loader" }),
        );
    };
    let failed: fn(&Peer, &Value) = |peer, command| {
        peer.reply(
            command,
            json!({ "frameId": PAGE_TARGET, "errorText": "net::ERR_FAILED" }),
        );
    };
    let loaded: fn(&Peer, &Value) = |peer, command| {
        peer.reply(
            command,
            json!({ "frameId": PAGE_TARGET, "loaderId": "loader" }),
        );
        peer.finish_loading(command);
    };
    for (navigate, expected) in [
        (
            still_loading,
            vec![WEB_STATE_LOADING, WEB_STATE_SUSPENDED, WEB_STATE_LOADING],
        ),
        (
            failed,
            vec![
                WEB_STATE_LOADING,
                WEB_STATE_FAILED,
                WEB_STATE_SUSPENDED,
                WEB_STATE_FAILED,
            ],
        ),
        (
            loaded,
            vec![
                WEB_STATE_LOADING,
                WEB_STATE_READY,
                WEB_STATE_SUSPENDED,
                WEB_STATE_READY,
            ],
        ),
    ] {
        let fake = FakeBrowser::start(move |peer, received| match received {
            Received::Command(command) if is_real_navigation(command) => {
                navigate(peer, command);
                true
            }
            _ => false,
        });
        let view = fake.open_view();
        fake.wait_for_navigation(1);
        fake.sync();
        assert!(view.request(Request::SetSuspended(true)));
        assert!(view.request(Request::SetSuspended(false)));
        fake.wait_for("the screencast to restart", 2, |received| {
            received.page_command("Page.startScreencast").is_some()
        });
        fake.sync();
        let mut states = Vec::new();
        assert_eq!(drain_codes(&view, &mut states), expected);
        if expected.last() == Some(&WEB_STATE_FAILED) {
            assert_eq!(states[3].detail, b"net::ERR_FAILED");
        }
    }
}

#[test]
fn malformed_protocol_replies_fail_try_call() {
    let _exclusive = exclusive();
    for (reply, expected_substring) in [
        (
            json!({ "error": { "code": -32000 } }),
            "Target.getTargets failed:",
        ),
        (json!({ "result": 42 }), "invalid result"),
        (json!({}), "invalid result"),
    ] {
        let fake = FakeBrowser::start(move |peer, received| match received {
            Received::Command(command) if command["method"] == "Target.getTargets" => {
                let mut body = reply.clone();
                body["id"] = command["id"].clone();
                peer.send(&body);
                true
            }
            _ => false,
        });
        let view = fake.open_view();
        let mut states = Vec::new();
        eventually("failure state", || {
            let codes = drain_codes(&view, &mut states);
            codes.contains(&WEB_STATE_FAILED).then_some(())
        });
        assert_eq!(
            states.iter().map(|state| state.code).collect::<Vec<_>>(),
            [WEB_STATE_LOADING, WEB_STATE_FAILED]
        );
        let detail = String::from_utf8_lossy(&states[1].detail);
        assert!(
            detail.contains(expected_substring),
            "expected {expected_substring:?} in {detail:?}"
        );
    }
}

#[test]
fn shared_surface_upload_validates_size_and_unlocks() {
    const ROW_BYTES: usize = 8;
    let surface = SharedSurface::create(2, 2).expect("surface");
    let pixels: Vec<u8> = (0u8..16).collect();
    assert!(surface.paint(|target, stride| {
        assert!(stride >= ROW_BYTES);
        assert_eq!(target.len(), stride * 2);
        for (row, source) in target.chunks_mut(stride).zip(pixels.chunks(ROW_BYTES)) {
            row[..ROW_BYTES].copy_from_slice(source);
        }
    }));
    assert_eq!(read_surface(&surface.descriptor()), pixels);
    assert!(!surface.is_in_use());
    let interrupted = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        surface.paint(|_, _| panic!("an expected failure while painting"));
    }));
    assert!(interrupted.is_err());
    assert_eq!(read_surface(&surface.descriptor()), pixels);
    assert!(!surface.is_in_use());
}

#[test]
fn a_request_to_an_exited_worker_leaves_the_view_dead() {
    let _exclusive = exclusive();
    let fake = FakeBrowser::start(|_, _| false);
    let view = fake.open_view();
    let mut states = Vec::new();
    eventually("the first state", || {
        (!drain_codes(&view, &mut states).is_empty()).then_some(())
    });
    assert!(view.request(Request::Close));
    eventually("the worker to exit", || {
        (!view.request(Request::Reload)).then_some(())
    });
    assert!(!view.drain(&mut Vec::new()).1);
}

#[test]
fn surface_rows_are_copied_only_into_a_usable_layout() {
    const ROW_BYTES: usize = 8;
    let mut target = [0u8; 4 * ROW_BYTES];
    let base = target.as_mut_ptr();
    unsafe {
        assert!(mapped_rows(std::ptr::null_mut(), ROW_BYTES, ROW_BYTES, 2).is_none());
        assert!(mapped_rows(base, ROW_BYTES - 1, ROW_BYTES, 2).is_none());
        let rows = mapped_rows(base, 2 * ROW_BYTES, ROW_BYTES, 2).expect("usable layout");
        assert_eq!(rows.len(), 4 * ROW_BYTES);
        for row in rows.chunks_mut(2 * ROW_BYTES) {
            row[..ROW_BYTES].fill(7);
        }
    }
    assert_eq!(
        target
            .chunks(ROW_BYTES)
            .map(|row| row[0])
            .collect::<Vec<_>>(),
        [7, 0, 7, 0]
    );
}
