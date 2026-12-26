use super::harness::{
    assert_nothing_left, browser_leaders, description, profiles, Harness, ENGINE_IN_USE, HEIGHT,
    WIDTH,
};
use super::site::Site;
use crate::abi::*;
use crate::bh_web_engine_entry;
use crate::browser::BrowserHub;
use crate::view::{Request, State, View, ViewSpec};
use std::mem::MaybeUninit;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::sync::{Arc, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

const TRANSPARENT: [u8; 4] = [0, 0, 0, 0];
const RED: [u8; 4] = [0, 0, 255, 255];
const GREEN: [u8; 4] = [0, 255, 0, 255];
const BLUE: [u8; 4] = [255, 0, 0, 255];
const YELLOW: [u8; 4] = [0, 255, 255, 255];
const CYAN: [u8; 4] = [255, 255, 0, 255];

fn close_to(seen: [u8; 4], expected: [u8; 4]) -> bool {
    seen.iter()
        .zip(expected)
        .all(|(channel, wanted)| channel.abs_diff(wanted) <= 3)
}

fn count(codes: &[u32], wanted: u32) -> usize {
    codes.iter().filter(|code| **code == wanted).count()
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
fn vtable_is_complete_and_rejects_invalid_calls() {
    let mut harness = Harness::start();
    let engine = harness.engine;
    assert_eq!(engine.abi, BH_ABI_VERSION);
    assert_eq!(engine.engine, BH_ENGINE_CHROME);
    assert!(engine.open.is_some() && engine.command.is_some() && engine.input.is_some());
    assert!(engine.tick.is_some() && engine.close.is_some() && engine.shutdown.is_some());
    let url = b"about:blank";
    let valid = description();
    for desc in [
        BhWebDesc { engine: 1, ..valid },
        BhWebDesc { w: 0, ..valid },
        BhWebDesc { h: 16_385, ..valid },
    ] {
        assert_eq!(harness.open_described(&desc, url), 0);
    }
    assert_eq!(harness.open_described(&valid, &[0xff, 0xfe]), 0);
    assert_eq!(harness.open_described(&valid, b""), 0);
    let open = engine.open.expect("open");
    assert_eq!(
        unsafe { open(std::ptr::null(), url.as_ptr(), url.len()) },
        0
    );
    assert_eq!(unsafe { open(&valid, std::ptr::null(), 4) }, 0);
    let command = engine.command.expect("command");
    assert_eq!(
        unsafe { command(1, WEB_CMD_NAVIGATE, std::ptr::null(), 4) },
        0
    );
    assert_eq!(harness.command(1, WEB_CMD_RELOAD, b""), 0);
    let input = engine.input.expect("input");
    assert_eq!(unsafe { input(1, std::ptr::null()) }, 0);
    assert_eq!(harness.tick(1), 0);
    harness.close(1);
    assert_nothing_left(&[]);
}

#[test]
fn a_transparent_overlay_renders_to_iosurfaces_and_follows_commands_and_input() {
    let site = Site::start();
    let mut harness = Harness::start();
    let view = harness.open(&site.url("/"));
    harness.wait(view, "ready", |log| {
        log.codes(view).contains(&WEB_STATE_READY)
    });
    assert_eq!(harness.log().codes(view)[0], WEB_STATE_LOADING);
    harness.wait_pixel(view, 210, 30, GREEN);
    harness.wait_pixel(view, 270, 30, GREEN);
    {
        let log = harness.log();
        let surface = log.surface.expect("surface");
        assert_eq!(surface.kind, BH_SURFACE_IOSURFACE);
        assert_eq!(surface.format, SURFACE_FORMAT_BGRA8);
        assert_eq!(surface.flags, SURFACE_FLAG_PREMULTIPLIED_ALPHA);
        assert_eq!((surface.w, surface.h), (WIDTH, HEIGHT));
        assert_eq!(log.pixel(0, 0), TRANSPARENT);
        assert_eq!(log.pixel(60, 30), TRANSPARENT);
        assert_eq!(log.pixel(319, 179), TRANSPARENT);
        assert_eq!(log.pixel(10, 10), RED);
        assert_eq!(log.pixel(49, 49), RED);
        assert_eq!(log.pixel(50, 50), TRANSPARENT);
        assert!(
            close_to(log.pixel(90, 30), [128, 0, 0, 128]),
            "{:?}",
            log.pixel(90, 30)
        );
        assert!(
            close_to(log.pixel(150, 30), [13, 25, 50, 64]),
            "{:?}",
            log.pixel(150, 30)
        );
    }

    harness.tick_for(view, Duration::from_millis(300));
    let settled = harness.log().frames;
    harness.tick_for(view, Duration::from_millis(500));
    assert_eq!(
        harness.log().frames,
        settled,
        "a static page must stay idle"
    );

    assert_eq!(harness.command(view, WEB_CMD_PROBE_ALPHA, b""), 1);
    harness.wait(view, "alpha probe", |log| {
        log.codes(view).contains(&WEB_STATE_ALPHA)
    });
    let counts = harness
        .log()
        .states
        .iter()
        .find(|state| state.1 == WEB_STATE_ALPHA)
        .map(|state| state.2.clone())
        .expect("counts");
    let box_area = 40 * 40;
    let transparent = u64::from(WIDTH * HEIGHT) - 10 * box_area;
    assert_eq!(
        counts,
        [transparent.to_ne_bytes(), (2 * box_area).to_ne_bytes()].concat()
    );

    assert_eq!(
        harness.command(
            view,
            WEB_CMD_SET_CSS,
            b"#opaque{background:rgb(255,255,0)!important}"
        ),
        1
    );
    harness.wait_pixel(view, 30, 30, YELLOW);

    harness.wait_pixel(view, 30, 90, RED);
    harness.click(view, 30.0, 90.0);
    harness.wait_pixel(view, 30, 90, GREEN);

    harness.click(view, 90.0, 90.0);
    harness.key(view, WEB_INPUT_CHAR, 0, 'q');
    harness.wait_pixel(view, 90, 90, GREEN);
    harness.key(view, WEB_INPUT_KEY_DOWN, 13, '\0');
    harness.key(view, WEB_INPUT_KEY_UP, 13, '\0');
    harness.wait_pixel(view, 90, 90, BLUE);

    harness.pointer(view, WEB_INPUT_WHEEL, 150.0, 90.0, 120.0);
    harness.wait_pixel(view, 150, 90, GREEN);

    let script = b"document.getElementById('evaluated').style.background='rgb(0,0,255)'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, script), 1);
    harness.wait_pixel(view, 210, 90, BLUE);
    let script =
        b"alert('blocking');document.getElementById('evaluated').style.background='rgb(255,255,0)'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, script), 1);
    harness.wait_pixel(view, 210, 90, YELLOW);
    assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[1]), 1);
    assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[0]), 1);

    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    harness.wait(view, "suspended", |log| {
        log.codes(view).contains(&WEB_STATE_SUSPENDED)
    });
    let frames = harness.log().frames;
    let script = b"document.getElementById('evaluated').style.background='rgb(0,255,0)'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, script), 1);
    harness.tick_for(view, Duration::from_millis(500));
    assert_eq!(harness.log().frames, frames);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
    harness.wait_pixel(view, 210, 90, GREEN);
    harness.wait_pixel(view, 270, 90, GREEN);
    assert_eq!(harness.log().codes(view).last(), Some(&WEB_STATE_READY));

    let ready_before = count(&harness.log().codes(view), WEB_STATE_READY);
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    harness.wait(view, "reload", |log| {
        count(&log.codes(view), WEB_STATE_READY) > ready_before
    });
    harness.wait_pixel(view, 30, 90, RED);
    harness.wait_pixel(view, 30, 30, YELLOW);

    let loads_before = count(&harness.log().codes(view), WEB_STATE_LOADING);
    let ready_before = count(&harness.log().codes(view), WEB_STATE_READY);
    assert_eq!(
        harness.command(view, WEB_CMD_EVAL_JS, b"location.reload()"),
        1
    );
    harness.wait(view, "page initiated reload", |log| {
        count(&log.codes(view), WEB_STATE_LOADING) > loads_before
            && count(&log.codes(view), WEB_STATE_READY) > ready_before
    });

    let second = site.url("/second");
    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, second.as_bytes()),
        1
    );
    harness.wait(view, "second page", |log| {
        log.states
            .iter()
            .any(|state| state.1 == WEB_STATE_READY && state.2 == second.as_bytes())
    });
    harness.wait_pixel(view, 90, 30, TRANSPARENT);
    harness.wait_pixel(view, 30, 30, YELLOW);
    let anchored = format!("{second}#anchor");
    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, anchored.as_bytes()),
        1
    );
    harness.wait(view, "same document navigation", |log| {
        log.states
            .iter()
            .any(|state| state.1 == WEB_STATE_READY && state.2 == anchored.as_bytes())
    });
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, b""), 1);
    harness.wait_pixel(view, 30, 30, CYAN);

    let closed_port = {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        listener.local_addr().expect("address").port()
    };
    let unreachable = format!("http://127.0.0.1:{closed_port}/");
    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, unreachable.as_bytes()),
        1
    );
    harness.wait(view, "failed", |log| {
        log.codes(view).contains(&WEB_STATE_FAILED)
    });
    harness.tick_for(view, Duration::from_millis(500));
    assert_eq!(harness.tick(view), 1);
    assert_eq!(count(&harness.log().codes(view), WEB_STATE_FAILED), 1);
    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, site.url("/").as_bytes()),
        1
    );
    harness.wait_pixel(view, 30, 30, RED);

    let groups: Vec<u32> = browser_leaders()
        .iter()
        .map(|leader| leader.group)
        .collect();
    assert_eq!((groups.len(), profiles().len()), (1, 1));
    harness.close_and_reap(view);
    assert_nothing_left(&groups);
    assert_eq!(harness.tick(view), 0);
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 0);
}

fn assert_in_page(harness: &mut Harness, view: u64, condition: &str) {
    let reset = b"document.getElementById('report').style.background='rgb(255,0,0)'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, reset), 1);
    harness.wait_pixel(view, 30, 30, RED);
    let report = format!(
        "document.getElementById('report').style.background=({condition})?'rgb(0,255,0)':'rgb(0,0,255)'"
    );
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, report.as_bytes()), 1);
    harness.wait_pixel(view, 30, 30, GREEN);
}

fn reload_and_wait(harness: &mut Harness, view: u64) {
    let ready_before = count(&harness.log().codes(view), WEB_STATE_READY);
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    harness.wait(view, "reload", |log| {
        count(&log.codes(view), WEB_STATE_READY) > ready_before
    });
}

#[test]
fn host_mute_covers_new_media_and_releases_only_what_it_muted() {
    let site = Site::start();
    let mut harness = Harness::start();
    let view = harness.open(&site.url("/media"));
    harness.wait_pixel(view, 30, 30, RED);
    let media = |id: &str| format!("document.getElementById('{id}').muted");
    let framed = "frames[0].document.getElementById('inner').muted";
    assert_in_page(&mut harness, view, &format!("!{}", media("plain")));

    assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[1]), 1);
    for condition in [
        format!("{}&&{}", media("plain"), media("preset")),
        framed.to_owned(),
        "new Audio().muted".to_owned(),
        "document.createElement('video').muted".to_owned(),
        "(window.early.play().catch(()=>{}),window.early.muted)".to_owned(),
        "(()=>{const audio=new Audio();audio.muted=false;return audio.muted;})()".to_owned(),
        "(()=>{const plain=document.getElementById('plain');plain.muted=false;return plain.muted;})()"
            .to_owned(),
        "(document.body.insertAdjacentHTML('beforeend','<audio id=late></audio>'),true)".to_owned(),
        media("late"),
    ] {
        assert_in_page(&mut harness, view, &condition);
    }

    reload_and_wait(&mut harness, view);
    assert_in_page(
        &mut harness,
        view,
        &format!("window.mutedAtLoad&&{}", media("plain")),
    );

    assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[0]), 1);
    assert_in_page(
        &mut harness,
        view,
        &format!(
            "!{}&&{}&&!new Audio().muted&&!{framed}",
            media("plain"),
            media("preset")
        ),
    );
    reload_and_wait(&mut harness, view);
    assert_in_page(
        &mut harness,
        view,
        &format!("!window.mutedAtLoad&&!{}", media("plain")),
    );
}

#[test]
fn an_invalid_address_reports_failed_and_never_ready() {
    let mut harness = Harness::start();
    let view = harness.open("not a url");
    harness.wait(view, "a verdict", |log| {
        let codes = log.codes(view);
        codes.contains(&WEB_STATE_FAILED) || codes.contains(&WEB_STATE_READY)
    });
    harness.tick_for(view, Duration::from_millis(300));
    assert_eq!(
        harness.log().codes(view),
        [WEB_STATE_LOADING, WEB_STATE_FAILED]
    );
}

#[test]
fn a_lost_browser_is_reported_once_and_reload_relaunches_it() {
    let site = Site::start();
    let mut harness = Harness::start();
    let view = harness.open(&site.url("/"));
    harness.wait_pixel(view, 30, 30, RED);
    let first = browser_leaders();
    assert_eq!(first.len(), 1);
    stop_process(first[0].pid);
    harness.wait(view, "crashed", |log| {
        log.codes(view).contains(&WEB_STATE_CRASHED)
    });
    assert_eq!(harness.tick(view), 0);
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, b""), 0);
    harness.tick_for(view, Duration::from_millis(100));
    assert_eq!(count(&harness.log().codes(view), WEB_STATE_CRASHED), 1);
    assert_nothing_left(&[first[0].group]);

    harness.log().pixels.clear();
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    harness.wait_pixel(view, 30, 30, RED);
    assert_eq!(harness.tick(view), 1);
    let second = browser_leaders();
    assert_eq!((second.len(), profiles().len()), (1, 1));
    assert_ne!(first[0].pid, second[0].pid);

    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, b"chrome://crash"),
        1
    );
    harness.wait(view, "renderer crash", |log| {
        count(&log.codes(view), WEB_STATE_CRASHED) == 2
    });
    harness.log().pixels.clear();
    assert_eq!(
        harness.command(view, WEB_CMD_NAVIGATE, site.url("/second").as_bytes()),
        1
    );
    harness.wait_pixel(view, 30, 30, CYAN);
    harness.shutdown();
    assert_nothing_left(&[second[0].group]);
}

#[test]
fn close_during_launch_and_shutdown_leave_no_browser_or_profile() {
    let site = Site::start();
    let mut harness = Harness::start();
    for delay in [0, 20, 80, 200] {
        let view = harness.open(&site.url("/"));
        thread::sleep(Duration::from_millis(delay));
        harness.close_and_reap(view);
        assert_nothing_left(&[]);
    }
    let first = harness.open(&site.url("/"));
    let second = harness.open(&site.url("/second"));
    assert_ne!(first, second);
    harness.wait_pixel(first, 30, 30, RED);
    harness.wait_pixel(second, 30, 30, CYAN);
    let groups: Vec<u32> = browser_leaders()
        .iter()
        .map(|leader| leader.group)
        .collect();
    assert_eq!((groups.len(), profiles().len()), (1, 1));
    harness.shutdown();
    assert_nothing_left(&groups);
    assert_eq!(harness.tick(first), 0);
    assert_eq!(
        harness.open_described(&description(), site.url("/").as_bytes()),
        0
    );
}

#[test]
fn a_browser_that_never_opens_devtools_reports_failed() {
    let _exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
    let script = std::env::temp_dir().join(format!("bobs-silent-browser-{}", std::process::id()));
    std::fs::write(&script, "#!/bin/sh\nexit 3\n").expect("script");
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).expect("mode");
    let hub = Arc::new(BrowserHub::default());
    let spec = ViewSpec {
        executable: script.clone(),
        width: 16,
        height: 16,
        frames_per_second: 30,
        url: "about:blank".to_owned(),
    };
    let view = View::open(spec, &hub).expect("view");
    let mut states: Vec<State> = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(10);
    while view.drain(&mut states).1 {
        assert!(Instant::now() < deadline, "no failure reported");
        thread::sleep(Duration::from_millis(5));
    }
    view.drain(&mut states);
    let codes: Vec<u32> = states.iter().map(|state| state.code).collect();
    assert_eq!(codes, [WEB_STATE_LOADING, WEB_STATE_FAILED]);
    assert!(!view.request(Request::ProbeAlpha));
    drop(view);
    hub.shutdown();
    std::fs::remove_file(&script).expect("cleanup");
    assert_nothing_left(&[]);
}

fn stop_process(pid: u32) {
    assert!(Command::new("kill")
        .args(["-9", &pid.to_string()])
        .status()
        .expect("kill")
        .success());
}

#[test]
fn views_share_one_browser_process_and_recover_together() {
    let site = Site::start();
    let mut harness = Harness::start();
    let first = harness.open(&site.url("/"));
    let second = harness.open(&site.url("/second"));
    harness.wait_pixel(first, 30, 30, RED);
    harness.wait_pixel(second, 30, 30, CYAN);
    let shared = browser_leaders();
    assert_eq!((shared.len(), profiles().len()), (1, 1));

    let store = b"document.cookie='seen=1';localStorage.setItem('seen','1')";
    assert_eq!(harness.command(first, WEB_CMD_EVAL_JS, store), 1);
    let isolated = b"document.getElementById('opaque').style.background=\
        (document.cookie||localStorage.length)?'rgb(255,0,0)':'rgb(0,255,0)'";
    assert_eq!(harness.command(second, WEB_CMD_EVAL_JS, isolated), 1);
    harness.wait_pixel(second, 30, 30, GREEN);

    stop_process(shared[0].pid);
    for view in [first, second] {
        harness.wait(view, "crashed", |log| {
            log.codes(view).contains(&WEB_STATE_CRASHED)
        });
        assert_eq!(harness.tick(view), 0);
    }
    assert_nothing_left(&[shared[0].group]);
    for view in [first, second] {
        assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    }
    harness.log().pixels.clear();
    harness.wait_pixel(first, 30, 30, RED);
    harness.wait_pixel(second, 30, 30, CYAN);
    let replacement = browser_leaders();
    assert_eq!((replacement.len(), profiles().len()), (1, 1));
    assert_ne!(replacement[0].pid, shared[0].pid);

    harness.close(first);
    harness.log().pixels.clear();
    let repaint = b"document.getElementById('opaque').style.background='rgb(255,255,0)'";
    assert_eq!(harness.command(second, WEB_CMD_EVAL_JS, repaint), 1);
    harness.wait_pixel(second, 30, 30, YELLOW);
    assert_eq!(browser_leaders().len(), 1);
    harness.close(second);
    harness.shutdown();
    assert_nothing_left(&[replacement[0].group]);
}

#[test]
fn a_slow_source_shows_every_settled_repaint_and_is_paced_in_motion() {
    const FRAMES_PER_SECOND: u32 = 30;
    let site = Site::start();
    let mut harness = Harness::start();
    let desc = BhWebDesc {
        fps: FRAMES_PER_SECOND,
        ..description()
    };
    let view = harness.open_described(&desc, site.url("/").as_bytes());
    harness.wait_pixel(view, 30, 30, RED);
    for (color, expected) in [
        ("rgb(0,255,0)", GREEN),
        ("rgb(0,0,255)", BLUE),
        ("rgb(255,255,0)", YELLOW),
        ("rgb(0,255,255)", CYAN),
    ] {
        harness.tick_for(view, Duration::from_millis(200));
        let repaint = format!("document.getElementById('opaque').style.background='{color}'");
        assert_eq!(
            harness.command(view, WEB_CMD_EVAL_JS, repaint.as_bytes()),
            1
        );
        harness.wait_pixel(view, 30, 30, expected);
    }
    for (steps, green) in [(40, 250), (41, 251), (42, 252)] {
        let animate = format!(
            "(()=>{{const box=document.getElementById('opaque');let step=0;\
             const paint=()=>{{const last=step++>={steps};\
             box.style.background=last?'rgb(0,{green},0)':`rgb(${{step}},0,9)`;\
             if(!last)requestAnimationFrame(paint);}};paint();}})()"
        );
        let before = harness.log().frames;
        assert_eq!(
            harness.command(view, WEB_CMD_EVAL_JS, animate.as_bytes()),
            1
        );
        harness.wait_pixel(view, 30, 30, [0, green, 0, 255]);
        let presented = harness.log().frames - before;
        assert!(
            presented <= steps as usize * 3 / 4,
            "{presented} frames for {steps} repaints"
        );
    }
}
