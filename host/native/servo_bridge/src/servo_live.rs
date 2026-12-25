use crate::abi::{self, BhInput};
use crate::backend::{
    Backend, BrowserView, Command, Emission, FramePacer, InputKind, SurfaceRing, ViewSpec,
};
use crate::surface::SharedSurface;
use dpi::PhysicalSize;
use servo::{
    Code, DeviceIntRect, DeviceIntSize, DevicePoint, EventLoopWaker, InputEvent, Key, KeyState,
    KeyboardEvent, LoadStatus, Location, Modifiers, MouseButton, MouseButtonAction,
    MouseButtonEvent, MouseMoveEvent, NamedKey, Opts, Preferences, RefreshDriver, RenderingContext,
    Servo, ServoBuilder, SoftwareRenderingContext, UserContentManager, UserScript, WebView,
    WebViewBuilder, WebViewDelegate, WheelDelta, WheelEvent, WheelMode,
};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ops::ControlFlow;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender, SyncSender};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::Duration;
use url::Url;

#[cfg(target_os = "windows")]
pub mod dxgi;

const SERVO_THREAD_STACK_BYTES: usize = 8 * 1024 * 1024;
const VIEW_OPEN_TIMEOUT: Duration = Duration::from_secs(30);
const RESET_TIMEOUT: Duration = Duration::from_secs(5);
const IDLE_SPIN_INTERVAL: Duration = Duration::from_millis(100);
const REQUESTS_PER_TURN: usize = 64;
const MAILBOX_STATE_CAPACITY: usize = 64;
const PAGE_THREAD_PREFIXES: [&str; 3] = ["Script#", "WW:", "SWW:"];

const MODIFIER_SHIFT: u32 = 1;
const MODIFIER_CONTROL: u32 = 2;
const MODIFIER_ALT: u32 = 4;
const MODIFIER_META: u32 = 8;
const SHORTCUT_MODIFIERS: u32 = MODIFIER_CONTROL | MODIFIER_ALT | MODIFIER_META;

const VIRTUAL_KEY_SPACE: u32 = 32;
const VIRTUAL_KEY_DIGIT_ZERO: u32 = 48;
const VIRTUAL_KEY_DIGIT_NINE: u32 = 57;
const VIRTUAL_KEY_LETTER_A: u32 = 65;
const VIRTUAL_KEY_LETTER_Z: u32 = 90;

const DIGIT_CODES: [Code; 10] = [
    Code::Digit0,
    Code::Digit1,
    Code::Digit2,
    Code::Digit3,
    Code::Digit4,
    Code::Digit5,
    Code::Digit6,
    Code::Digit7,
    Code::Digit8,
    Code::Digit9,
];

const LETTER_CODES: [Code; 26] = [
    Code::KeyA,
    Code::KeyB,
    Code::KeyC,
    Code::KeyD,
    Code::KeyE,
    Code::KeyF,
    Code::KeyG,
    Code::KeyH,
    Code::KeyI,
    Code::KeyJ,
    Code::KeyK,
    Code::KeyL,
    Code::KeyM,
    Code::KeyN,
    Code::KeyO,
    Code::KeyP,
    Code::KeyQ,
    Code::KeyR,
    Code::KeyS,
    Code::KeyT,
    Code::KeyU,
    Code::KeyV,
    Code::KeyW,
    Code::KeyX,
    Code::KeyY,
    Code::KeyZ,
];

const OBS_STUDIO_SHIM: &str = "(()=>{if(window.obsstudio)return;window.obsstudio={\
pluginVersion:'2.24.0',\
getControlLevel(callback){if(typeof callback==='function')callback(0);},\
onVisibilityChange:null,\
onActiveChange:null};})()";

static NEXT_PAGE: AtomicU64 = AtomicU64::new(1);
static NEXT_GENERATION: AtomicU64 = AtomicU64::new(1);

pub struct ServoBackend {
    generation: u64,
}

impl ServoBackend {
    pub fn start() -> Self {
        Self {
            generation: NEXT_GENERATION.fetch_add(1, Ordering::Relaxed),
        }
    }
}

impl Backend for ServoBackend {
    fn create_view(&self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
        let url = Url::parse(spec.url).ok()?;
        let requests = runtime()?.clone();
        let page = NEXT_PAGE.fetch_add(1, Ordering::Relaxed);
        let mailbox = Arc::new(Mutex::new(Mailbox::default()));
        let (reply, opened) = mpsc::sync_channel(1);
        requests
            .send(Request::Open {
                page,
                generation: self.generation,
                width: spec.width,
                height: spec.height,
                frames_per_second: spec.frames_per_second,
                url,
                mailbox: Arc::clone(&mailbox),
                reply,
            })
            .ok()?;
        let view = ServoView {
            page,
            requests,
            mailbox,
            suspended: false,
        };
        (opened.recv_timeout(VIEW_OPEN_TIMEOUT) == Ok(true))
            .then(|| Box::new(view) as Box<dyn BrowserView>)
    }
}

impl Drop for ServoBackend {
    fn drop(&mut self) {
        let Some(Some(requests)) = RUNTIME.get() else {
            return;
        };
        let (reply, reset) = mpsc::sync_channel(1);
        let request = Request::Reset {
            generation: self.generation,
            reply,
        };
        if requests.send(request).is_ok() {
            let _ = reset.recv_timeout(RESET_TIMEOUT);
        }
    }
}

#[derive(Default)]
struct Mailbox {
    states: Vec<(u32, Vec<u8>)>,
    frame: Option<(Arc<SharedSurface>, u64)>,
    crashed: bool,
}

fn is_terminal_state(code: u32) -> bool {
    matches!(code, abi::WEB_STATE_CRASHED | abi::WEB_STATE_FAILED)
}

impl Mailbox {
    fn push_state(&mut self, code: u32, detail: Vec<u8>) {
        if self.states.len() >= MAILBOX_STATE_CAPACITY {
            let disposable = self
                .states
                .iter()
                .position(|(queued, _)| !is_terminal_state(*queued));
            match disposable {
                Some(index) => {
                    self.states.remove(index);
                }
                None if is_terminal_state(code) => {
                    self.states.remove(0);
                }
                None => return,
            }
        }
        self.states.push((code, detail));
    }
}

fn lock(mailbox: &Mutex<Mailbox>) -> MutexGuard<'_, Mailbox> {
    mailbox.lock().unwrap_or_else(PoisonError::into_inner)
}

enum PageCommand {
    Reload,
    Navigate(Url),
    SetCss(String),
    EvaluateScript(String),
    SetMuted(bool),
    SetSuspended(bool),
    ProbeAlpha,
}

enum Request {
    Open {
        page: u64,
        generation: u64,
        width: u32,
        height: u32,
        frames_per_second: u32,
        url: Url,
        mailbox: Arc<Mutex<Mailbox>>,
        reply: SyncSender<bool>,
    },
    Command {
        page: u64,
        command: PageCommand,
    },
    Input {
        page: u64,
        event: InputEvent,
    },
    Tick {
        page: u64,
        target_ns: u64,
    },
    Close {
        page: u64,
    },
    Reset {
        generation: u64,
        reply: SyncSender<()>,
    },
    Wake,
}

struct ServoView {
    page: u64,
    requests: Sender<Request>,
    mailbox: Arc<Mutex<Mailbox>>,
    suspended: bool,
}

impl ServoView {
    fn send(&self, request: Request) -> bool {
        self.requests.send(request).is_ok()
    }
}

impl BrowserView for ServoView {
    fn apply(&mut self, command: Command<'_>) -> bool {
        let restarts_page = matches!(command, Command::Reload | Command::Navigate(_));
        if lock(&self.mailbox).crashed && !restarts_page {
            return false;
        }
        let suspension = match command {
            Command::SetSuspended(suspended) => Some(suspended),
            _ => None,
        };
        let command = match command {
            Command::Reload => PageCommand::Reload,
            Command::Navigate(address) => match Url::parse(address) {
                Ok(url) => PageCommand::Navigate(url),
                Err(_) => return false,
            },
            Command::SetCss(css) => PageCommand::SetCss(css.to_owned()),
            Command::EvaluateScript(script) => PageCommand::EvaluateScript(script.to_owned()),
            Command::SetMuted(muted) => PageCommand::SetMuted(muted),
            Command::SetSuspended(suspended) => {
                if suspended {
                    lock(&self.mailbox).frame = None;
                }
                PageCommand::SetSuspended(suspended)
            }
            Command::ProbeAlpha => PageCommand::ProbeAlpha,
        };
        let request = Request::Command {
            page: self.page,
            command,
        };
        if !restarts_page {
            let sent = self.send(request);
            if let (true, Some(suspended)) = (sent, suspension) {
                self.suspended = suspended;
            }
            return sent;
        }
        let mut mailbox = lock(&self.mailbox);
        let sent = self.send(request);
        if sent {
            mailbox.crashed = false;
        }
        sent
    }

    fn forward(&mut self, kind: InputKind, event: &BhInput) -> bool {
        if lock(&self.mailbox).crashed {
            return false;
        }
        let events = input_events(kind, event);
        !events.is_empty()
            && events.into_iter().all(|event| {
                self.send(Request::Input {
                    page: self.page,
                    event,
                })
            })
    }

    fn tick(&mut self, target_ns: u64, outbox: &mut Vec<Emission>) -> bool {
        let crashed = {
            let mut mailbox = lock(&self.mailbox);
            outbox.extend(
                mailbox
                    .states
                    .drain(..)
                    .map(|(code, detail)| Emission::State { code, detail }),
            );
            if let Some((surface, pts_ns)) = mailbox.frame.take() {
                outbox.push(Emission::Frame { surface, pts_ns });
            }
            mailbox.crashed
        };
        if crashed {
            return false;
        }
        if self.suspended {
            return true;
        }
        let embedder_alive = self.send(Request::Tick {
            page: self.page,
            target_ns,
        });
        if !embedder_alive {
            lock(&self.mailbox).crashed = true;
            outbox.push(Emission::State {
                code: abi::WEB_STATE_CRASHED,
                detail: Vec::new(),
            });
        }
        embedder_alive
    }
}

impl Drop for ServoView {
    fn drop(&mut self) {
        self.send(Request::Close { page: self.page });
    }
}

fn finite(value: f32) -> f32 {
    if value.is_finite() {
        value
    } else {
        0.0
    }
}

fn modifiers_of(mask: u32) -> Modifiers {
    [
        (MODIFIER_SHIFT, Modifiers::SHIFT),
        (MODIFIER_CONTROL, Modifiers::CONTROL),
        (MODIFIER_ALT, Modifiers::ALT),
        (MODIFIER_META, Modifiers::META),
    ]
    .into_iter()
    .filter(|(bit, _)| mask & bit != 0)
    .fold(Modifiers::empty(), |held, (_, modifier)| held | modifier)
}

fn named_key(virtual_key: u32) -> NamedKey {
    match virtual_key {
        8 => NamedKey::Backspace,
        9 => NamedKey::Tab,
        13 => NamedKey::Enter,
        16 => NamedKey::Shift,
        17 => NamedKey::Control,
        18 => NamedKey::Alt,
        20 => NamedKey::CapsLock,
        27 => NamedKey::Escape,
        33 => NamedKey::PageUp,
        34 => NamedKey::PageDown,
        35 => NamedKey::End,
        36 => NamedKey::Home,
        37 => NamedKey::ArrowLeft,
        38 => NamedKey::ArrowUp,
        39 => NamedKey::ArrowRight,
        40 => NamedKey::ArrowDown,
        45 => NamedKey::Insert,
        46 => NamedKey::Delete,
        91 => NamedKey::Meta,
        112 => NamedKey::F1,
        113 => NamedKey::F2,
        114 => NamedKey::F3,
        115 => NamedKey::F4,
        116 => NamedKey::F5,
        117 => NamedKey::F6,
        118 => NamedKey::F7,
        119 => NamedKey::F8,
        120 => NamedKey::F9,
        121 => NamedKey::F10,
        122 => NamedKey::F11,
        123 => NamedKey::F12,
        _ => NamedKey::Unidentified,
    }
}

fn virtual_key_press(virtual_key: u32, mask: u32) -> (Key, Code) {
    let printable = |character: char, code: Code| {
        let key = if mask & SHORTCUT_MODIFIERS == 0 {
            Key::Named(NamedKey::Unidentified)
        } else {
            Key::Character(character.to_string())
        };
        (key, code)
    };
    match virtual_key {
        VIRTUAL_KEY_SPACE => printable(' ', Code::Space),
        VIRTUAL_KEY_DIGIT_ZERO..=VIRTUAL_KEY_DIGIT_NINE => {
            let offset = (virtual_key - VIRTUAL_KEY_DIGIT_ZERO) as u8;
            printable(char::from(b'0' + offset), DIGIT_CODES[usize::from(offset)])
        }
        VIRTUAL_KEY_LETTER_A..=VIRTUAL_KEY_LETTER_Z => {
            let offset = (virtual_key - VIRTUAL_KEY_LETTER_A) as u8;
            let first = if mask & MODIFIER_SHIFT == 0 {
                b'a'
            } else {
                b'A'
            };
            printable(
                char::from(first + offset),
                LETTER_CODES[usize::from(offset)],
            )
        }
        _ => (Key::Named(named_key(virtual_key)), Code::Unidentified),
    }
}

fn keyboard(state: KeyState, key: Key, code: Code, mask: u32) -> InputEvent {
    InputEvent::Keyboard(KeyboardEvent::new_without_event(
        state,
        key,
        code,
        Location::Standard,
        modifiers_of(mask),
        false,
        false,
    ))
}

fn input_events(kind: InputKind, event: &BhInput) -> Vec<InputEvent> {
    let point = DevicePoint::new(finite(event.x), finite(event.y));
    let button = |action| {
        InputEvent::MouseButton(MouseButtonEvent::new(
            action,
            MouseButton::from(event.key),
            point.into(),
        ))
    };
    let physical_key = |state| {
        let (key, code) = virtual_key_press(event.key, event.mods);
        keyboard(state, key, code, event.mods)
    };
    match kind {
        InputKind::PointerMove => vec![InputEvent::MouseMove(MouseMoveEvent::new(point.into()))],
        InputKind::PointerDown => vec![button(MouseButtonAction::Down)],
        InputKind::PointerUp => vec![button(MouseButtonAction::Up)],
        InputKind::Wheel => vec![InputEvent::Wheel(WheelEvent::new(
            WheelDelta {
                x: f64::from(finite(event.dx)),
                y: f64::from(finite(event.dy)),
                z: 0.0,
                mode: WheelMode::DeltaPixel,
            },
            point.into(),
            modifiers_of(event.mods),
        ))],
        InputKind::KeyDown => vec![physical_key(KeyState::Down)],
        InputKind::KeyUp => vec![physical_key(KeyState::Up)],
        InputKind::Text => char::from_u32(event.text_utf32)
            .filter(|character| !character.is_control())
            .map(|character| {
                [KeyState::Down, KeyState::Up]
                    .map(|state| {
                        let key = Key::Character(character.to_string());
                        keyboard(state, key, Code::Unidentified, 0)
                    })
                    .to_vec()
            })
            .unwrap_or_default(),
    }
}

static RUNTIME: OnceLock<Option<Sender<Request>>> = OnceLock::new();

fn runtime() -> Option<&'static Sender<Request>> {
    RUNTIME
        .get_or_init(|| {
            let (requests, inbox) = mpsc::channel();
            let waker_requests = requests.clone();
            std::thread::Builder::new()
                .name("bloody-servo".to_owned())
                .stack_size(SERVO_THREAD_STACK_BYTES)
                .spawn(move || run_embedder(waker_requests, &inbox))
                .ok()
                .map(|_| requests)
        })
        .as_ref()
}

#[derive(Clone)]
struct ChannelWaker {
    requests: Sender<Request>,
    pending: Arc<AtomicBool>,
}

impl EventLoopWaker for ChannelWaker {
    fn clone_box(&self) -> Box<dyn EventLoopWaker> {
        Box::new(self.clone())
    }

    fn wake(&self) {
        if !self.pending.swap(true, Ordering::AcqRel) {
            let _ = self.requests.send(Request::Wake);
        }
    }
}

fn build_servo(waker: ChannelWaker) -> Servo {
    let preferences = Preferences {
        shell_background_color_rgba: [0.0, 0.0, 0.0, 0.0],
        dom_servo_helpers_enabled: cfg!(feature = "servo-crash-test"),
        ..Preferences::default()
    };
    let options = Opts {
        hard_fail: false,
        ..Opts::default()
    };
    ServoBuilder::default()
        .opts(options)
        .preferences(preferences)
        .event_loop_waker(Box::new(waker))
        .build()
}

fn on_page_thread() -> bool {
    std::thread::current().name().is_some_and(|name| {
        PAGE_THREAD_PREFIXES
            .iter()
            .any(|prefix| name.starts_with(prefix))
    })
}

fn route_page_panics_to(servo: &Servo) {
    servo.setup_logging();
    let report_to_host = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |panic| {
        report_to_host(panic);
        if on_page_thread() {
            log::error!("{panic}");
        }
    }));
}

struct Embedder {
    pages: HashMap<u64, Page>,
    servo: Servo,
    wake_pending: Arc<AtomicBool>,
}

impl Embedder {
    fn start(requests: Sender<Request>) -> Self {
        let wake_pending = Arc::new(AtomicBool::new(false));
        let servo = build_servo(ChannelWaker {
            requests,
            pending: Arc::clone(&wake_pending),
        });
        route_page_panics_to(&servo);
        Self {
            pages: HashMap::new(),
            servo,
            wake_pending,
        }
    }

    fn turn(&mut self, inbox: &Receiver<Request>) -> ControlFlow<()> {
        let parked = self.pages.values().all(|page| page.events.suspended.get());
        let first = if parked {
            inbox.recv().map_err(|_| RecvTimeoutError::Disconnected)
        } else {
            inbox.recv_timeout(IDLE_SPIN_INTERVAL)
        };
        if matches!(first, Err(RecvTimeoutError::Disconnected)) {
            return ControlFlow::Break(());
        }
        for request in first
            .into_iter()
            .chain(inbox.try_iter())
            .take(REQUESTS_PER_TURN)
        {
            self.handle(request);
        }
        self.servo.spin_event_loop();
        for page in self.pages.values_mut() {
            page.finish_load();
            page.produce_frame();
        }
        ControlFlow::Continue(())
    }

    fn handle(&mut self, request: Request) {
        match request {
            Request::Open {
                page,
                generation,
                width,
                height,
                frames_per_second,
                url,
                mailbox,
                reply,
            } => {
                let size = PhysicalSize::new(width, height);
                let opened = Page::open(
                    &self.servo,
                    generation,
                    size,
                    frames_per_second,
                    url,
                    mailbox,
                );
                let succeeded = opened.is_some();
                if let Some(opened) = opened {
                    self.pages.insert(page, opened);
                }
                let _ = reply.send(succeeded);
            }
            Request::Command { page, command } => {
                if let Some(page) = self.pages.get_mut(&page) {
                    page.apply(command);
                }
            }
            Request::Input { page, event } => {
                if let Some(page) = self.pages.get(&page) {
                    page.input(event);
                }
            }
            Request::Tick { page, target_ns } => {
                if let Some(page) = self.pages.get_mut(&page) {
                    page.tick(target_ns);
                }
            }
            Request::Close { page } => {
                self.pages.remove(&page);
            }
            Request::Reset { generation, reply } => {
                self.pages.retain(|_, page| page.generation > generation);
                self.servo.spin_event_loop();
                let _ = reply.send(());
            }
            Request::Wake => self.wake_pending.store(false, Ordering::Release),
        }
    }
}

fn survive_panics(mut turn: impl FnMut() -> ControlFlow<()>) {
    while !matches!(
        catch_unwind(AssertUnwindSafe(&mut turn)),
        Ok(ControlFlow::Break(()))
    ) {}
}

fn run_embedder(requests: Sender<Request>, inbox: &Receiver<Request>) {
    let mut embedder = Embedder::start(requests);
    survive_panics(|| embedder.turn(inbox));
}

#[derive(Default)]
struct HostRefreshDriver {
    frame_starts: RefCell<Vec<Box<dyn Fn() + Send + 'static>>>,
}

impl HostRefreshDriver {
    fn start_frame(&self) {
        for start in self.frame_starts.take() {
            start();
        }
    }
}

impl RefreshDriver for HostRefreshDriver {
    fn observe_next_frame(&self, start_frame_callback: Box<dyn Fn() + Send + 'static>) {
        self.frame_starts.borrow_mut().push(start_frame_callback);
    }
}

struct PageEvents {
    mailbox: Arc<Mutex<Mailbox>>,
    address: RefCell<String>,
    frame_ready: Cell<bool>,
    loading: Cell<bool>,
    just_loaded: Cell<bool>,
    crashed: Cell<bool>,
    suspended: Cell<bool>,
}

impl PageEvents {
    fn new(mailbox: Arc<Mutex<Mailbox>>, address: String) -> Self {
        Self {
            mailbox,
            address: RefCell::new(address),
            frame_ready: Cell::new(false),
            loading: Cell::new(false),
            just_loaded: Cell::new(false),
            crashed: Cell::new(false),
            suspended: Cell::new(false),
        }
    }

    fn detail(&self) -> Vec<u8> {
        self.address.borrow().clone().into_bytes()
    }

    fn report(&self, code: u32) {
        let detail = self.detail();
        lock(&self.mailbox).push_state(code, detail);
    }

    fn begin_load(&self) {
        self.crashed.set(false);
        self.loading.set(true);
        self.just_loaded.set(false);
        self.report(abi::WEB_STATE_LOADING);
    }

    fn complete_load(&self) {
        if !self.loading.replace(false) {
            return;
        }
        self.just_loaded.set(true);
        if !self.suspended.get() {
            self.report(abi::WEB_STATE_READY);
        }
    }

    fn suspend(&self) {
        self.suspended.set(true);
        let detail = self.detail();
        let mut mailbox = lock(&self.mailbox);
        mailbox.frame = None;
        mailbox.push_state(abi::WEB_STATE_SUSPENDED, detail);
    }

    fn resume(&self) {
        self.suspended.set(false);
        self.frame_ready.set(true);
        self.report(if self.loading.get() {
            abi::WEB_STATE_LOADING
        } else {
            abi::WEB_STATE_READY
        });
    }

    fn record_crash(&self) {
        if self.crashed.replace(true) {
            return;
        }
        self.loading.set(false);
        self.just_loaded.set(false);
        let detail = self.detail();
        let mut mailbox = lock(&self.mailbox);
        mailbox.crashed = true;
        mailbox.frame = None;
        mailbox.push_state(abi::WEB_STATE_CRASHED, detail);
    }
}

impl WebViewDelegate for PageEvents {
    fn notify_url_changed(&self, _webview: WebView, url: Url) {
        if !self.crashed.get() {
            *self.address.borrow_mut() = url.into();
        }
    }

    fn notify_new_frame_ready(&self, _webview: WebView) {
        self.frame_ready.set(true);
    }

    fn notify_load_status_changed(&self, _webview: WebView, status: LoadStatus) {
        if self.crashed.get() {
            return;
        }
        match status {
            LoadStatus::Started if !self.loading.get() => self.begin_load(),
            LoadStatus::Complete => self.complete_load(),
            _ => {}
        }
    }

    fn notify_crashed(&self, _webview: WebView, _reason: String, _backtrace: Option<String>) {
        self.record_crash();
    }
}

fn script_string_literal(text: &str) -> String {
    let mut literal = String::from("\"");
    for character in text.chars() {
        match character {
            '"' | '\\' => {
                literal.push('\\');
                literal.push(character);
            }
            '\u{2028}' | '\u{2029}' => {
                literal.push_str(&format!("\\u{:04x}", u32::from(character)));
            }
            _ if character.is_control() => {
                literal.push_str(&format!("\\u{:04x}", u32::from(character)));
            }
            _ => literal.push(character),
        }
    }
    literal.push('"');
    literal
}

fn custom_css_script(css: &str) -> String {
    format!(
        "(()=>{{const css={literal};\
const apply=()=>{{const parent=document.head||document.documentElement;if(!parent)return;\
let style=document.querySelector('style#__bobs_custom_css');\
if(!(style instanceof HTMLStyleElement)){{style=document.createElement('style');style.id='__bobs_custom_css';}}\
style.textContent=css;parent.appendChild(style);}};\
apply();\
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',apply,{{once:true}});\
if(document.readyState!=='complete')window.addEventListener('load',apply,{{once:true}});}})()",
        literal = script_string_literal(css)
    )
}

fn visibility_script(visible: bool) -> String {
    format!(
        "(()=>{{const visible={visible};const studio=window.obsstudio;\
if(studio&&typeof studio.onVisibilityChange==='function')studio.onVisibilityChange(visible);\
if(studio&&typeof studio.onActiveChange==='function')studio.onActiveChange(visible);\
window.dispatchEvent(new CustomEvent('obsSourceVisibleChanged',{{detail:{{visible}}}}));\
window.dispatchEvent(new CustomEvent('obsSourceActiveChanged',{{detail:{{active:visible}}}}));}})()"
    )
}

fn mute_script(muted: bool) -> String {
    format!("document.querySelectorAll('audio,video').forEach(media=>{{media.muted={muted};}})")
}

#[derive(Clone, Copy)]
struct AlphaCounts {
    transparent: u64,
    translucent: u64,
}

impl AlphaCounts {
    fn of_rgba(pixels: &[u8]) -> Self {
        let empty = Self {
            transparent: 0,
            translucent: 0,
        };
        pixels.chunks_exact(4).fold(empty, |counts, pixel| {
            let alpha = pixel[3];
            Self {
                transparent: counts.transparent + u64::from(alpha == 0),
                translucent: counts.translucent + u64::from(alpha != 0 && alpha != u8::MAX),
            }
        })
    }

    fn payload(self) -> Vec<u8> {
        [
            self.transparent.to_ne_bytes(),
            self.translucent.to_ne_bytes(),
        ]
        .concat()
    }
}

#[cfg(target_os = "windows")]
fn upload(surface: &SharedSurface, rgba: &[u8]) -> bool {
    dxgi::with_producer_gpu(|gpu| surface.upload_rgba(gpu, rgba)) == Some(true)
}

#[cfg(not(target_os = "windows"))]
fn upload(surface: &SharedSurface, rgba: &[u8]) -> bool {
    surface.upload_rgba(rgba)
}

struct Page {
    generation: u64,
    webview: WebView,
    content: Rc<UserContentManager>,
    context: Rc<SoftwareRenderingContext>,
    refresh: Rc<HostRefreshDriver>,
    events: Rc<PageEvents>,
    css_script: Option<Rc<UserScript>>,
    css: String,
    muted: bool,
    pacer: FramePacer,
    granted_ns: Option<u64>,
    surfaces: SurfaceRing,
    alpha: Option<AlphaCounts>,
}

impl Page {
    fn open(
        servo: &Servo,
        generation: u64,
        size: PhysicalSize<u32>,
        frames_per_second: u32,
        url: Url,
        mailbox: Arc<Mutex<Mailbox>>,
    ) -> Option<Self> {
        let refresh = Rc::new(HostRefreshDriver::default());
        let context =
            Rc::new(SoftwareRenderingContext::new_with_refresh_driver(size, refresh.clone()).ok()?);
        context.make_current().ok()?;
        let content = Rc::new(UserContentManager::new(servo));
        content.add_script(Rc::new(UserScript::new(OBS_STUDIO_SHIM.to_owned(), None)));
        let events = Rc::new(PageEvents::new(mailbox, url.to_string()));
        events.begin_load();
        let webview = WebViewBuilder::new(servo, context.clone())
            .url(url)
            .delegate(events.clone())
            .user_content_manager(content.clone())
            .build();
        Some(Self {
            generation,
            webview,
            content,
            context,
            refresh,
            events,
            css_script: None,
            css: String::new(),
            muted: false,
            pacer: FramePacer::new(frames_per_second),
            granted_ns: None,
            surfaces: SurfaceRing::new(size.width, size.height),
            alpha: None,
        })
    }

    fn run(&self, script: String) {
        self.webview.evaluate_javascript(script, |_| {});
    }

    fn load(&self, url: Url) {
        *self.events.address.borrow_mut() = url.to_string();
        self.events.begin_load();
        self.webview.load(url);
    }

    fn apply(&mut self, command: PageCommand) {
        let restarts_page = matches!(command, PageCommand::Reload | PageCommand::Navigate(_));
        if self.events.crashed.get() && !restarts_page {
            return;
        }
        match command {
            PageCommand::Reload => {
                let recovery = Url::parse(&self.events.address.borrow()).ok();
                match recovery.filter(|_| self.events.crashed.get()) {
                    Some(url) => self.load(url),
                    None => {
                        self.events.begin_load();
                        self.webview.reload();
                    }
                }
            }
            PageCommand::Navigate(url) => self.load(url),
            PageCommand::SetCss(css) => self.set_css(css),
            PageCommand::EvaluateScript(script) => self.run(script),
            PageCommand::SetMuted(muted) => {
                self.muted = muted;
                self.run(mute_script(muted));
            }
            PageCommand::SetSuspended(suspended) => self.set_suspended(suspended),
            PageCommand::ProbeAlpha => {
                if let Some(counts) = self.alpha {
                    lock(&self.events.mailbox).push_state(abi::WEB_STATE_ALPHA, counts.payload());
                }
            }
        }
    }

    fn input(&self, event: InputEvent) {
        if !self.events.crashed.get() {
            self.webview.notify_input_event(event);
        }
    }

    fn set_css(&mut self, css: String) {
        if let Some(previous) = self.css_script.take() {
            self.content.remove_script(previous);
        }
        let script = custom_css_script(&css);
        let registered = Rc::new(UserScript::new(script.clone(), None));
        self.content.add_script(registered.clone());
        self.css_script = Some(registered);
        self.css = css;
        self.run(script);
    }

    fn set_suspended(&mut self, suspended: bool) {
        if suspended == self.events.suspended.get() {
            return;
        }
        self.granted_ns = None;
        self.pacer.reset();
        self.run(visibility_script(!suspended));
        if suspended {
            self.webview.hide();
            self.events.suspend();
        } else {
            self.webview.show();
            self.events.resume();
        }
    }

    fn tick(&mut self, target_ns: u64) {
        let idle = self.events.suspended.get() || self.events.crashed.get();
        if !idle && self.pacer.is_due(target_ns) {
            self.granted_ns = Some(target_ns);
            self.refresh.start_frame();
        }
    }

    fn finish_load(&mut self) {
        if !self.events.just_loaded.replace(false) {
            return;
        }
        if !self.css.is_empty() {
            self.run(custom_css_script(&self.css));
        }
        if self.muted {
            self.run(mute_script(true));
        }
    }

    fn produce_frame(&mut self) {
        let idle = self.events.suspended.get() || self.events.crashed.get();
        if idle || !self.events.frame_ready.get() {
            return;
        }
        let Some(pts_ns) = self.granted_ns.take() else {
            return;
        };
        self.events.frame_ready.set(false);
        if self.context.make_current().is_err() {
            return;
        }
        self.webview.paint();
        let size = self.context.size();
        let bounds =
            DeviceIntRect::from_size(DeviceIntSize::new(size.width as i32, size.height as i32));
        let image = self.context.read_to_image(bounds);
        self.context.present();
        let Some(image) = image else {
            return;
        };
        let rgba = image.as_raw();
        match self.surfaces.publish(|surface| upload(surface, rgba)) {
            Some(surface) => {
                lock(&self.events.mailbox).frame = Some((surface, pts_ns));
                self.alpha = Some(AlphaCounts::of_rgba(rgba));
            }
            None => self.events.frame_ready.set(true),
        }
    }
}

#[cfg(test)]
mod tests;
