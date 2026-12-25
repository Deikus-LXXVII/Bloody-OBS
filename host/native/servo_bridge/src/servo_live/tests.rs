use super::script_string_literal;
use crate::abi::*;
use crate::test_harness::{CapturedFrame, Harness};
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
    let offset = (row * frame.surface.w + column) as usize * 4;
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
        assert_eq!(frame.surface.flags, SURFACE_FLAG_PREMULTIPLIED_ALPHA);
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

#[test]
fn script_literals_escape_quotes_backslashes_and_line_breaks() {
    assert_eq!(
        script_string_literal("a\"b\\c\nd\u{2028}"),
        "\"a\\\"b\\\\c\\u000ad\\u2028\""
    );
}
