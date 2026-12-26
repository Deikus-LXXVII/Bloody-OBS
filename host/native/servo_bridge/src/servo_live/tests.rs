use super::{
    input_events, script_string_literal, turn_patience, PageActivity, ServoBackend, ServoView,
    FRAME_POLL_INTERVAL, IDLE_SPIN_INTERVAL,
};
use crate::abi::*;
use crate::backend::{BrowserView, Command, InputKind};
use crate::page_state::{lock, Mailbox};
use crate::test_harness::{CapturedFrame, Harness};
use servo::{InputEvent, Key, NamedKey};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

const WIDTH: u32 = 200;
const HEIGHT: u32 = 100;
const PATIENCE: Duration = Duration::from_secs(60);
const FRAME_INTERVAL: Duration = Duration::from_millis(16);

const RED: [u8; 4] = [155, 44, 63, 255];
const GREEN: [u8; 4] = [0, 255, 0, 255];
const BLUE: [u8; 4] = [0, 0, 255, 255];
const WHITE: [u8; 4] = [255, 255, 255, 255];
const CLEAR: [u8; 4] = [0, 0, 0, 0];

fn page(body: &str) -> String {
    let markup = format!("<!doctype html><html><head><style>html,body{{margin:0;background:transparent;overflow:hidden}}div,input,button{{position:absolute;box-sizing:border-box}}</style></head>{body}</html>");
    format!(
        "data:text/html,{}",
        markup.replace('%', "%25").replace('#', "%23")
    )
}

fn showcase() -> String {
    page(
        "<body onload=\"const studio=window.obsstudio;document.getElementById('studio').style.background=studio&&studio.pluginVersion&&typeof studio.getControlLevel==='function'?'#00ff00':'#0000ff'\">\
<div id=\"red\" style=\"left:0;top:0;width:40px;height:40px;background:#9b2c3f\"></div>\
<div id=\"semi\" style=\"left:50px;top:0;width:40px;height:40px;background:rgba(235,229,218,0.5)\"></div>\
<div id=\"studio\" style=\"left:100px;top:0;width:20px;height:20px;background:#ffffff\"></div></body>",
    )
}

fn rgba(frame: &CapturedFrame, column: u32, row: u32) -> [u8; 4] {
    let stored_row = if frame.surface.flags & SURFACE_FLAG_FLIP_Y == 0 {
        row
    } else {
        frame.surface.h - 1 - row
    };
    let offset = (stored_row * frame.surface.w + column) as usize * 4;
    let [first, second, third, alpha]: [u8; 4] = frame.pixels[offset..offset + 4]
        .try_into()
        .expect("four channels");
    if cfg!(target_os = "macos") {
        [third, second, first, alpha]
    } else {
        [first, second, third, alpha]
    }
}

fn latest_pixel(harness: &Harness, view: u64, column: u32, row: u32) -> Option<[u8; 4]> {
    harness
        .log()
        .frames
        .iter()
        .rev()
        .find(|frame| frame.view == view)
        .map(|frame| rgba(frame, column, row))
}

fn drive(harness: &mut Harness, view: u64, waiting_for: &str, done: impl Fn(&Harness) -> bool) {
    let started = Instant::now();
    while !done(harness) {
        assert!(
            started.elapsed() < PATIENCE,
            "timed out waiting for {waiting_for}; states {:?}",
            harness.log().states
        );
        harness.tick(view);
        std::thread::sleep(FRAME_INTERVAL);
    }
}

fn settle(harness: &mut Harness, view: u64, ticks: u32) {
    for _ in 0..ticks {
        harness.tick(view);
        std::thread::sleep(FRAME_INTERVAL);
    }
}

fn await_pixel(harness: &mut Harness, view: u64, column: u32, row: u32, colour: [u8; 4]) {
    let waiting_for = format!("{colour:?} at {column},{row}");
    drive(harness, view, &waiting_for, |harness| {
        latest_pixel(harness, view, column, row) == Some(colour)
    });
}

fn state_count(harness: &Harness, view: u64, code: u32) -> usize {
    harness
        .log()
        .states
        .iter()
        .filter(|state| state.0 == view && state.1 == code)
        .count()
}

fn await_state(harness: &mut Harness, view: u64, code: u32, occurrences: usize) {
    let waiting_for = format!("state {code} x{occurrences}");
    drive(harness, view, &waiting_for, |harness| {
        state_count(harness, view, code) >= occurrences
    });
}

fn alpha_census(frame: &CapturedFrame) -> (u64, u64, u64) {
    frame
        .pixels
        .chunks_exact(4)
        .fold(
            (0, 0, 0),
            |(transparent, translucent, opaque), pixel| match pixel[3] {
                0 => (transparent + 1, translucent, opaque),
                u8::MAX => (transparent, translucent, opaque + 1),
                _ => (transparent, translucent + 1, opaque),
            },
        )
}

fn text_input(codepoint: char) -> BhInput {
    BhInput {
        kind: WEB_INPUT_CHAR,
        mods: 0,
        x: 0.0,
        y: 0.0,
        dx: 0.0,
        dy: 0.0,
        key: 0,
        text_utf32: u32::from(codepoint),
    }
}

#[test]
fn transparent_page_renders_shared_frames_and_obeys_commands() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let started = Instant::now();
    let view = harness.open(&showcase(), 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, RED);
    await_pixel(&mut harness, view, 110, 10, GREEN);
    let first_content = started.elapsed();
    assert_eq!(
        harness.state_codes()[..2],
        [WEB_STATE_LOADING, WEB_STATE_READY]
    );

    let (transparent, translucent, opaque) = {
        let log = harness.log();
        let frame = log.frames.last().expect("frame");
        assert_eq!((frame.surface.w, frame.surface.h), (WIDTH, HEIGHT));
        assert_ne!(frame.surface.handle, 0);
        assert_eq!(
            frame.surface.flags,
            SURFACE_FLAG_PREMULTIPLIED_ALPHA | SURFACE_FLAG_FLIP_Y
        );
        if cfg!(target_os = "windows") {
            assert_eq!(frame.surface.kind, BH_SURFACE_DXGI_NT_HANDLE);
            assert_eq!(frame.surface.format, BH_IMAGE_RGBA8);
        } else {
            assert_eq!(frame.surface.kind, BH_SURFACE_IOSURFACE);
            assert_eq!(frame.surface.format, SURFACE_FORMAT_BGRA8);
        }
        let [red, green, blue, alpha] = rgba(frame, 70, 20);
        assert!((127..=128).contains(&alpha), "alpha {alpha}");
        assert!(red.abs_diff(118) <= 2 && green.abs_diff(115) <= 2 && blue.abs_diff(109) <= 2);
        assert_eq!(rgba(frame, 180, 80), CLEAR);
        for pixel in frame.pixels.chunks_exact(4) {
            assert!(pixel[..3].iter().all(|channel| *channel <= pixel[3]));
        }
        alpha_census(frame)
    };
    println!(
        "servo {WIDTH}x{HEIGHT}: transparent={transparent} translucent={translucent} opaque={opaque} first_content_ms={}",
        first_content.as_millis()
    );
    assert_eq!((transparent, translucent, opaque), (16_400, 1_600, 2_000));

    assert_eq!(harness.command(view, WEB_CMD_PROBE_ALPHA, b""), 1);
    await_state(&mut harness, view, WEB_STATE_ALPHA, 1);
    let probe = harness
        .log()
        .payloads
        .iter()
        .find(|payload| payload.1 == WEB_STATE_ALPHA)
        .map(|payload| payload.2.clone())
        .expect("alpha payload");
    assert_eq!(
        probe,
        [transparent.to_ne_bytes(), translucent.to_ne_bytes()].concat()
    );

    assert_eq!(
        harness.command(view, WEB_CMD_SET_CSS, b"#red{display:none !important}"),
        1
    );
    await_pixel(&mut harness, view, 20, 20, CLEAR);
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, b""), 1);
    await_pixel(&mut harness, view, 20, 20, RED);

    let recolour = b"document.getElementById('red').style.background='#0000ff'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, recolour), 1);
    await_pixel(&mut harness, view, 20, 20, BLUE);

    let persistent = b"#studio::after{content:\"\\\"\";} #semi{display:none}";
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, persistent), 1);
    await_pixel(&mut harness, view, 70, 20, CLEAR);
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    await_state(&mut harness, view, WEB_STATE_READY, 2);
    await_pixel(&mut harness, view, 20, 20, RED);
    await_pixel(&mut harness, view, 70, 20, CLEAR);
    assert_eq!(state_count(&harness, view, WEB_STATE_LOADING), 2);

    let next = page("<body><div id=\"semi\" style=\"left:0;top:0;width:200px;height:100px;background:#0000ff\"></div><div style=\"left:0;top:0;width:200px;height:100px;background:#ffffff\"></div><div style=\"left:0;top:0;width:10px;height:10px;background:#00ff00\"></div></body>");
    assert_eq!(harness.command(view, WEB_CMD_NAVIGATE, next.as_bytes()), 1);
    await_state(&mut harness, view, WEB_STATE_READY, 3);
    await_pixel(&mut harness, view, 5, 5, GREEN);
    await_pixel(&mut harness, view, 150, 80, WHITE);
    assert_eq!(harness.command(view, WEB_CMD_NAVIGATE, b"not a url"), 0);
    assert_eq!(harness.command(view, WEB_CMD_SET_MUTED, &[1]), 1);
}

#[test]
fn forwarded_pointer_wheel_and_keys_reach_the_page() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let url = page(
        "<body>\
<div id=\"click\" style=\"left:0;top:0;width:40px;height:40px;background:#ffffff\"></div>\
<div id=\"move\" style=\"left:50px;top:0;width:40px;height:40px;background:#ffffff\"></div>\
<div id=\"wheel\" style=\"left:100px;top:0;width:40px;height:40px;background:#ffffff\"></div>\
<div id=\"enter\" style=\"left:150px;top:0;width:40px;height:40px;background:#ffffff\"></div>\
<input id=\"field\" style=\"left:0;top:50px;width:80px;height:30px\">\
<div id=\"typed\" style=\"left:100px;top:50px;width:40px;height:40px;background:#ffffff\"></div>\
<script>\
const paint=(id,colour)=>document.getElementById(id).style.background=colour;\
document.getElementById('click').addEventListener('click',()=>paint('click','#00ff00'));\
document.getElementById('move').addEventListener('mousemove',()=>paint('move','#00ff00'));\
document.getElementById('wheel').addEventListener('wheel',event=>paint('wheel',event.deltaY?'#00ff00':'#0000ff'));\
document.addEventListener('keydown',event=>{if(event.key==='Enter')paint('enter',event.shiftKey?'#0000ff':'#00ff00');});\
document.getElementById('field').addEventListener('input',event=>paint('typed',event.target.value==='q'?'#00ff00':'#0000ff'));\
</script></body>",
    );
    let view = harness.open(&url, 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, WHITE);

    assert_eq!(harness.input(view, WEB_INPUT_MOVE, 20.0, 20.0), 1);
    assert_eq!(harness.input(view, WEB_INPUT_DOWN, 20.0, 20.0), 1);
    assert_eq!(harness.input(view, WEB_INPUT_UP, 20.0, 20.0), 1);
    await_pixel(&mut harness, view, 20, 20, GREEN);

    assert_eq!(harness.input(view, WEB_INPUT_MOVE, 70.0, 20.0), 1);
    await_pixel(&mut harness, view, 70, 20, GREEN);

    let wheel = BhInput {
        kind: WEB_INPUT_WHEEL,
        mods: 0,
        x: 120.0,
        y: 20.0,
        dx: 0.0,
        dy: -40.0,
        key: 0,
        text_utf32: 0,
    };
    assert_eq!(harness.send_input(view, wheel), 1);
    await_pixel(&mut harness, view, 120, 20, GREEN);

    for kind in [WEB_INPUT_MOVE, WEB_INPUT_DOWN, WEB_INPUT_UP] {
        assert_eq!(harness.input(view, kind, 40.0, 65.0), 1);
    }
    settle(&mut harness, view, 10);
    assert_eq!(harness.send_input(view, text_input('q')), 1);
    await_pixel(&mut harness, view, 120, 70, GREEN);

    let enter = BhInput {
        kind: WEB_INPUT_KEY_DOWN,
        mods: 1,
        x: 0.0,
        y: 0.0,
        dx: 0.0,
        dy: 0.0,
        key: 13,
        text_utf32: 0,
    };
    assert_eq!(harness.send_input(view, enter), 1);
    await_pixel(&mut harness, view, 170, 20, BLUE);
    assert_eq!(
        harness.send_input(
            view,
            BhInput {
                kind: WEB_INPUT_KEY_UP,
                ..enter
            }
        ),
        1
    );
}

#[test]
fn animation_advances_only_when_the_host_ticks_and_views_stay_independent() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let animated = page(
        "<body><div id=\"bar\" style=\"left:0;top:0;width:1px;height:10px;background:#ffffff\"></div>\
<script>let frames=0;const step=()=>{frames=Math.min(frames+1,200);document.getElementById('bar').style.width=frames+'px';requestAnimationFrame(step);};requestAnimationFrame(step);</script></body>",
    );
    let view = harness.open(&animated, 60);
    let solid = page("<body style=\"background:#00ff00;width:100%;height:100%\"><div style=\"left:0;top:0;width:100vw;height:100vh;background:#00ff00\"></div></body>");
    let small_desc = crate::test_harness::description(64, 48, 30);
    let small = harness.open_described(&small_desc, solid.as_bytes());
    assert_ne!(small, 0);

    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 2, 2, WHITE);
    await_state(&mut harness, small, WEB_STATE_READY, 1);
    await_pixel(&mut harness, small, 63, 47, GREEN);
    assert_eq!(
        harness
            .log()
            .frames
            .iter()
            .filter(|frame| frame.view == small)
            .map(|frame| (frame.surface.w, frame.surface.h))
            .next_back(),
        Some((64, 48))
    );

    let bar_length = |harness: &Harness| {
        let log = harness.log();
        let frame = log
            .frames
            .iter()
            .rev()
            .find(|frame| frame.view == view)
            .expect("animated frame");
        (0..WIDTH)
            .take_while(|column| rgba(frame, *column, 2)[3] != 0)
            .count()
    };
    let frames_of_view = |harness: &Harness| {
        harness
            .log()
            .frames
            .iter()
            .filter(|frame| frame.view == view)
            .count()
    };
    let before = frames_of_view(&harness);
    let length_before_run = bar_length(&harness);
    let started = Instant::now();
    settle(&mut harness, view, 30);
    let delivered = frames_of_view(&harness) - before;
    let paced_ms = started.elapsed().as_millis() / delivered.max(1) as u128;
    let length_before_pause = bar_length(&harness);
    let advanced_while_ticking = length_before_pause - length_before_run;
    std::thread::sleep(Duration::from_secs(1));
    settle(&mut harness, view, 3);
    let advanced_after_pause = bar_length(&harness) - length_before_pause;
    println!("servo animation: {delivered} frames over 30 ticks, {paced_ms} ms per delivered frame, {advanced_while_ticking} animation callbacks, bar advanced {advanced_after_pause} px after a 1 s host pause and 3 ticks");
    assert!(delivered >= 15, "delivered {delivered}");
    assert!(advanced_after_pause <= 6, "advanced {advanced_after_pause}");
    harness.close(small);
    assert_eq!(harness.tick(small), 0);
}

#[test]
fn suspension_stops_frames_and_notifies_the_page() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let url = page(
        "<body><div id=\"box\" style=\"left:0;top:0;width:40px;height:40px;background:#ffffff\"></div>\
<script>let hidden=0;window.addEventListener('load',()=>{window.obsstudio.onVisibilityChange=visible=>{if(!visible)hidden+=1;document.getElementById('box').style.background=visible&&hidden===1?'#00ff00':'#0000ff';};});</script></body>",
    );
    let view = harness.open(&url, 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, WHITE);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    await_state(&mut harness, view, WEB_STATE_SUSPENDED, 1);
    let frames = harness.log().frames.len();
    settle(&mut harness, view, 20);
    assert_eq!(harness.log().frames.len(), frames);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
    await_state(&mut harness, view, WEB_STATE_READY, 2);
    await_pixel(&mut harness, view, 20, 20, GREEN);
}

#[test]
fn the_event_loop_polls_quickly_only_while_a_live_page_awaits_the_gpu() {
    use PageActivity::{AwaitingGpu, Live, Parked};
    let patience = |activities: &[PageActivity]| turn_patience(activities.iter().copied());
    assert_eq!(patience(&[]), None);
    assert_eq!(patience(&[Parked, Parked]), None);
    assert_eq!(patience(&[Parked, Live]), Some(IDLE_SPIN_INTERVAL));
    assert_eq!(
        patience(&[Live, AwaitingGpu, Parked]),
        Some(FRAME_POLL_INTERVAL)
    );
}

#[test]
fn an_alpha_probe_sent_before_the_first_frame_is_answered_once_by_that_frame() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    assert_eq!(harness.command(view, WEB_CMD_PROBE_ALPHA, b""), 1);
    await_state(&mut harness, view, WEB_STATE_ALPHA, 1);
    settle(&mut harness, view, 5);
    assert_eq!(state_count(&harness, view, WEB_STATE_ALPHA), 1);
}

fn alpha_payload(harness: &Harness) -> Vec<u8> {
    let log = harness.log();
    log.payloads
        .iter()
        .rev()
        .find(|payload| payload.1 == WEB_STATE_ALPHA)
        .map(|payload| payload.2.clone())
        .expect("alpha payload")
}

#[test]
fn an_alpha_probe_on_a_suspended_page_describes_its_last_frame() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, RED);
    settle(&mut harness, view, 5);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    await_state(&mut harness, view, WEB_STATE_SUSPENDED, 1);
    settle(&mut harness, view, 5);
    for answers in 1..=2 {
        assert_eq!(harness.command(view, WEB_CMD_PROBE_ALPHA, b""), 1);
        await_state(&mut harness, view, WEB_STATE_ALPHA, answers);
        let expected = [16_400u64.to_ne_bytes(), 1_600u64.to_ne_bytes()].concat();
        assert_eq!(alpha_payload(&harness), expected);
    }
}

#[test]
fn an_alpha_probe_on_a_page_suspended_before_its_first_frame_waits_for_resume() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    assert_eq!(harness.command(view, WEB_CMD_PROBE_ALPHA, b""), 1);
    await_state(&mut harness, view, WEB_STATE_SUSPENDED, 1);
    settle(&mut harness, view, 10);
    assert_eq!(state_count(&harness, view, WEB_STATE_ALPHA), 0);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
    await_state(&mut harness, view, WEB_STATE_ALPHA, 1);
}

#[cfg(target_os = "macos")]
#[test]
fn a_suspended_page_frees_its_surfaces_and_paints_again_after_resume() {
    use crate::test_harness::surface_is_alive;

    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    await_pixel(&mut harness, view, 20, 20, RED);
    let published: Vec<u64> = {
        let log = harness.log();
        assert!(log
            .frames
            .windows(2)
            .all(|pair| pair[0].pts_ns < pair[1].pts_ns));
        log.frames
            .iter()
            .map(|frame| frame.surface.handle)
            .collect()
    };
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    await_state(&mut harness, view, WEB_STATE_SUSPENDED, 1);
    settle(&mut harness, view, 5);
    assert!(!published.iter().any(|handle| surface_is_alive(*handle)));
    let frames = harness.log().frames.len();
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
    drive(&mut harness, view, "a frame after resume", |harness| {
        harness.log().frames.len() > frames && latest_pixel(harness, view, 20, 20) == Some(RED)
    });
}

#[cfg(feature = "servo-crash-test")]
#[test]
fn a_panicking_page_reports_crashed_once_and_recovers_on_reload() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let url = page(
        "<body><button style=\"left:0;top:0;width:100px;height:100px;border:0;background:#9b2c3f\" onclick=\"ServoTestUtils.panic()\"></button></body>",
    );
    let view = harness.open(&url, 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 50, 50, RED);
    for kind in [WEB_INPUT_MOVE, WEB_INPUT_DOWN, WEB_INPUT_UP] {
        assert_eq!(harness.input(view, kind, 50.0, 50.0), 1);
    }
    await_state(&mut harness, view, WEB_STATE_CRASHED, 1);
    assert_eq!(harness.tick(view), 0);
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, b""), 0);
    assert_eq!(harness.input(view, WEB_INPUT_MOVE, 1.0, 1.0), 0);
    let frames = harness.log().frames.len();
    assert_eq!(harness.command(view, WEB_CMD_RELOAD, b""), 1);
    await_state(&mut harness, view, WEB_STATE_READY, 2);
    drive(&mut harness, view, "a frame after recovery", |harness| {
        harness.log().frames.len() > frames && latest_pixel(harness, view, 50, 50) == Some(RED)
    });
    assert_eq!(state_count(&harness, view, WEB_STATE_CRASHED), 1);
}

#[test]
fn unusable_urls_do_not_open_and_shutdown_allows_a_new_engine() {
    {
        let harness = Harness::start(WIDTH, HEIGHT);
        let desc = crate::test_harness::description(WIDTH, HEIGHT, 60);
        assert_eq!(harness.open_described(&desc, b"not a url"), 0);
    }
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    await_pixel(&mut harness, view, 20, 20, RED);
}

fn key_input(kind: u32, key: u32, mods: u32) -> BhInput {
    BhInput {
        kind,
        mods,
        x: 0.0,
        y: 0.0,
        dx: 0.0,
        dy: 0.0,
        key,
        text_utf32: 0,
    }
}

fn keys_of(event: &BhInput) -> Vec<Key> {
    let kind = InputKind::parse(event).expect("known input kind");
    input_events(kind, event)
        .into_iter()
        .map(|input| match input {
            InputEvent::Keyboard(keyboard) => keyboard.event.key.clone(),
            other => panic!("not a keyboard event: {other:?}"),
        })
        .collect()
}

#[test]
fn a_restart_keeps_the_crash_flag_when_the_embedder_is_gone() {
    let (requests, inbox) = mpsc::channel();
    let mailbox = Arc::new(Mutex::new(Mailbox {
        crashed: true,
        ..Mailbox::default()
    }));
    let mut view = ServoView {
        page: 0,
        requests,
        mailbox: Arc::clone(&mailbox),
        suspended: false,
    };
    drop(inbox);
    assert!(!view.apply(Command::Reload));
    assert!(lock(&mailbox).crashed);
}

#[test]
fn a_suspended_view_does_not_wake_the_embedder_when_ticked() {
    let (requests, inbox) = mpsc::channel();
    let mut view = ServoView {
        page: 0,
        requests,
        mailbox: Arc::new(Mutex::new(Mailbox::default())),
        suspended: false,
    };
    let mut outbox = Vec::new();
    assert!(view.apply(Command::SetSuspended(true)));
    assert_eq!(inbox.try_iter().count(), 1);
    assert!(view.tick(0, &mut outbox));
    assert_eq!(inbox.try_iter().count(), 0);
    assert!(view.apply(Command::SetSuspended(false)));
    assert!(view.tick(0, &mut outbox));
    assert_eq!(inbox.try_iter().count(), 2);
}

#[test]
fn printable_keys_carry_a_character_only_for_shortcuts_and_text() {
    let unidentified = Key::Named(NamedKey::Unidentified);
    for virtual_key in [32, 48, 57, 65, 90] {
        for mods in [0, 1] {
            let event = key_input(WEB_INPUT_KEY_DOWN, virtual_key, mods);
            assert_eq!(
                keys_of(&event),
                std::slice::from_ref(&unidentified),
                "{virtual_key}"
            );
        }
    }
    let character = |text: &str| Key::Character(text.to_owned());
    for (virtual_key, mods, expected) in [
        (65, 2, "a"),
        (90, 3, "Z"),
        (48, 4, "0"),
        (57, 8, "9"),
        (32, 2, " "),
    ] {
        let event = key_input(WEB_INPUT_KEY_UP, virtual_key, mods);
        assert_eq!(keys_of(&event), [character(expected)], "{virtual_key}");
    }
    for (virtual_key, expected) in [
        (20, NamedKey::CapsLock),
        (112, NamedKey::F1),
        (123, NamedKey::F12),
    ] {
        let event = key_input(WEB_INPUT_KEY_DOWN, virtual_key, 0);
        assert_eq!(keys_of(&event), [Key::Named(expected)]);
    }
    assert!(keys_of(&text_input('\u{1}')).is_empty());
    let surrogate = BhInput {
        text_utf32: 0xd800,
        ..text_input('a')
    };
    assert!(keys_of(&surrogate).is_empty());
}

#[test]
fn typed_text_appears_once_and_shortcuts_select_it() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let url = page(
        "<body>\
<input id=\"field\" style=\"left:0;top:50px;width:80px;height:30px\">\
<div id=\"typed\" style=\"left:100px;top:50px;width:40px;height:40px;background:#ffffff\"></div>\
<div id=\"named\" style=\"left:150px;top:50px;width:40px;height:40px;background:#ffffff\"></div>\
<script>\
const field=document.getElementById('field');\
const paint=(id,colour)=>document.getElementById(id).style.background=colour;\
const show=()=>paint('typed',field.value==='aQ'?'#00ff00':field.value==='z'?'#0000ff':'#9b2c3f');\
field.addEventListener('input',show);\
const seen=[];\
document.addEventListener('keydown',event=>{seen.push(event.key);if(seen.includes('F5')&&seen.includes('CapsLock'))paint('named','#00ff00');});\
</script></body>",
    );
    let view = harness.open(&url, 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 120, 70, WHITE);
    for kind in [WEB_INPUT_MOVE, WEB_INPUT_DOWN, WEB_INPUT_UP] {
        assert_eq!(harness.input(view, kind, 40.0, 65.0), 1);
    }
    settle(&mut harness, view, 10);

    for (virtual_key, mods, character) in [(65, 0, 'a'), (81, 1, 'Q')] {
        let down = key_input(WEB_INPUT_KEY_DOWN, virtual_key, mods);
        assert_eq!(harness.send_input(view, down), 1);
        let typed = BhInput {
            mods,
            ..text_input(character)
        };
        assert_eq!(harness.send_input(view, typed), 1);
        let up = key_input(WEB_INPUT_KEY_UP, virtual_key, mods);
        assert_eq!(harness.send_input(view, up), 1);
    }
    await_pixel(&mut harness, view, 120, 70, GREEN);
    assert_eq!(harness.send_input(view, text_input('\u{1}')), 0);

    let shortcut_modifier = if cfg!(target_os = "macos") { 8 } else { 2 };
    let select_all = key_input(WEB_INPUT_KEY_DOWN, 65, shortcut_modifier);
    assert_eq!(harness.send_input(view, select_all), 1);
    assert_eq!(harness.send_input(view, text_input('z')), 1);
    await_pixel(&mut harness, view, 120, 70, BLUE);

    for virtual_key in [116, 20] {
        let down = key_input(WEB_INPUT_KEY_DOWN, virtual_key, 0);
        assert_eq!(harness.send_input(view, down), 1);
    }
    await_pixel(&mut harness, view, 170, 70, GREEN);
}

#[test]
fn custom_css_ignores_page_elements_and_leaves_no_global() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let url = page(
        "<body><div id=\"__bobs_custom_css\" style=\"left:100px;top:0;width:1px;height:1px\"></div>\
<div id=\"box\" style=\"left:0;top:0;width:40px;height:40px;background:#ffffff\"></div></body>",
    );
    let view = harness.open(&url, 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, WHITE);
    let green = b"#box{background:#00ff00 !important}";
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, green), 1);
    await_pixel(&mut harness, view, 20, 20, GREEN);
    let blue = b"#box{background:#0000ff !important}";
    assert_eq!(harness.command(view, WEB_CMD_SET_CSS, blue), 1);
    await_pixel(&mut harness, view, 20, 20, BLUE);
    let report = b"const clean=window.__bobsCustomCss===undefined&&document.querySelectorAll('style#__bobs_custom_css').length===1;const box=document.getElementById('box');document.querySelector('style#__bobs_custom_css').remove();box.style.background=clean?'#9b2c3f':'#ffffff'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, report), 1);
    await_pixel(&mut harness, view, 20, 20, RED);
}

#[test]
fn a_late_reset_from_an_older_backend_keeps_newer_views() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    await_pixel(&mut harness, view, 20, 20, RED);
    drop(ServoBackend { generation: 0 });
    let recolour = b"document.getElementById('red').style.background='#0000ff'";
    assert_eq!(harness.command(view, WEB_CMD_EVAL_JS, recolour), 1);
    await_pixel(&mut harness, view, 20, 20, BLUE);
}

#[test]
fn navigating_while_suspended_reports_ready_only_after_resume() {
    let mut harness = Harness::start(WIDTH, HEIGHT);
    let view = harness.open(&showcase(), 60);
    await_state(&mut harness, view, WEB_STATE_READY, 1);
    await_pixel(&mut harness, view, 20, 20, RED);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[1]), 1);
    await_state(&mut harness, view, WEB_STATE_SUSPENDED, 1);
    let next = page(
        "<body><div style=\"left:0;top:0;width:40px;height:40px;background:#00ff00\"></div></body>",
    );
    assert_eq!(harness.command(view, WEB_CMD_NAVIGATE, next.as_bytes()), 1);
    await_state(&mut harness, view, WEB_STATE_LOADING, 2);
    settle(&mut harness, view, 30);
    assert_eq!(state_count(&harness, view, WEB_STATE_READY), 1);
    assert_eq!(harness.command(view, WEB_CMD_SET_SUSPENDED, &[0]), 1);
    await_state(&mut harness, view, WEB_STATE_READY, 2);
    await_pixel(&mut harness, view, 20, 20, GREEN);
}

#[test]
fn script_literals_escape_quotes_backslashes_and_line_breaks() {
    assert_eq!(
        script_string_literal("a\"b\\c\nd\u{2028}"),
        "\"a\\\"b\\\\c\\u000ad\\u2028\""
    );
}
