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
    RgbaImage, Servo, ServoBuilder, SoftwareRenderingContext, UserContentManager, UserScript,
    WebView, WebViewBuilder, WebViewDelegate, WheelDelta, WheelEvent, WheelMode,
};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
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

const MODIFIER_SHIFT: u32 = 1;
const MODIFIER_CONTROL: u32 = 2;
const MODIFIER_ALT: u32 = 4;
const MODIFIER_META: u32 = 8;

const OBS_STUDIO_SHIM: &str = "(()=>{if(window.obsstudio)return;window.obsstudio={\
pluginVersion:'2.24.0',\
getControlLevel(callback){if(typeof callback==='function')callback(0);},\
onVisibilityChange:null,\
onActiveChange:null};})()";

static NEXT_PAGE: AtomicU64 = AtomicU64::new(1);

pub struct ServoBackend;

impl Backend for ServoBackend {
    fn create_view(&mut self, spec: &ViewSpec<'_>) -> Option<Box<dyn BrowserView>> {
        let url = Url::parse(spec.url).ok()?;
        let requests = runtime()?.clone();
        let page = NEXT_PAGE.fetch_add(1, Ordering::Relaxed);
        let mailbox = Arc::new(Mutex::new(Mailbox::default()));
        let (reply, opened) = mpsc::sync_channel(1);
        requests
            .send(Request::Open {
                page,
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
        if requests.send(Request::Reset { reply }).is_ok() {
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
        reply: SyncSender<()>,
    },
    Wake,
}

struct ServoView {
    page: u64,
    requests: Sender<Request>,
    mailbox: Arc<Mutex<Mailbox>>,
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
        if restarts_page {
            lock(&self.mailbox).crashed = false;
        }
        self.send(Request::Command {
            page: self.page,
            command,
        })
    }

    fn forward(&mut self, kind: InputKind, event: &BhInput) -> bool {
        if lock(&self.mailbox).crashed {
            return false;
        }
        input_events(kind, event).into_iter().all(|event| {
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
        _ => NamedKey::Unidentified,
    }
}

fn keyboard(state: KeyState, key: Key, mask: u32) -> InputEvent {
    InputEvent::Keyboard(KeyboardEvent::new_without_event(
        state,
        key,
        Code::Unidentified,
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
        InputKind::KeyDown => vec![keyboard(
            KeyState::Down,
            Key::Named(named_key(event.key)),
            event.mods,
        )],
        InputKind::KeyUp => vec![keyboard(
            KeyState::Up,
            Key::Named(named_key(event.key)),
            event.mods,
        )],
        InputKind::Text => char::from_u32(event.text_utf32)
            .filter(|character| !character.is_control())
            .map(|character| {
                [KeyState::Down, KeyState::Up]
                    .map(|state| keyboard(state, Key::Character(character.to_string()), event.mods))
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

fn route_page_panics_to(servo: &Servo) {
    servo.setup_logging();
    let report_to_stderr = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |panic| {
        log::error!("{panic}");
        report_to_stderr(panic);
    }));
}

fn run_embedder(requests: Sender<Request>, inbox: &Receiver<Request>) {
    let wake_pending = Arc::new(AtomicBool::new(false));
    let servo = build_servo(ChannelWaker {
        requests,
        pending: Arc::clone(&wake_pending),
    });
    route_page_panics_to(&servo);
    let mut pages: HashMap<u64, Page> = HashMap::new();
    loop {
        let first = if pages.is_empty() {
            inbox.recv().map_err(|_| RecvTimeoutError::Disconnected)
        } else {
            inbox.recv_timeout(IDLE_SPIN_INTERVAL)
        };
        if matches!(first, Err(RecvTimeoutError::Disconnected)) {
            return;
        }
        for request in first.into_iter().chain(inbox.try_iter()) {
            match request {
                Request::Open {
                    page,
                    width,
                    height,
                    frames_per_second,
                    url,
                    mailbox,
                    reply,
                } => {
                    let size = PhysicalSize::new(width, height);
                    let opened = Page::open(&servo, size, frames_per_second, url, mailbox);
                    let succeeded = opened.is_some();
                    if let Some(opened) = opened {
                        pages.insert(page, opened);
                    }
                    let _ = reply.send(succeeded);
                }
                Request::Command { page, command } => {
                    if let Some(page) = pages.get_mut(&page) {
                        page.apply(command);
                    }
                }
                Request::Input { page, event } => {
                    if let Some(page) = pages.get(&page) {
                        page.webview.notify_input_event(event);
                    }
                }
                Request::Tick { page, target_ns } => {
                    if let Some(page) = pages.get_mut(&page) {
                        page.tick(target_ns);
                    }
                }
                Request::Close { page } => {
                    pages.remove(&page);
                }
                Request::Reset { reply } => {
                    pages.clear();
                    servo.spin_event_loop();
                    let _ = reply.send(());
                }
                Request::Wake => wake_pending.store(false, Ordering::Release),
            }
        }
        servo.spin_event_loop();
        for page in pages.values_mut() {
            page.finish_load();
            page.produce_frame();
        }
    }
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
}

impl PageEvents {
    fn report(&self, code: u32) {
        let detail = self.address.borrow().clone().into_bytes();
        lock(&self.mailbox).states.push((code, detail));
    }

    fn begin_load(&self) {
        self.crashed.set(false);
        self.loading.set(true);
        self.just_loaded.set(false);
        self.report(abi::WEB_STATE_LOADING);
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
            LoadStatus::Complete if self.loading.replace(false) => {
                self.just_loaded.set(true);
                self.report(abi::WEB_STATE_READY);
            }
            _ => {}
        }
    }

    fn notify_crashed(&self, _webview: WebView, _reason: String, _backtrace: Option<String>) {
        if self.crashed.replace(true) {
            return;
        }
        self.loading.set(false);
        lock(&self.mailbox).crashed = true;
        self.report(abi::WEB_STATE_CRASHED);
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
        "(()=>{{window.__bobsCustomCss={literal};\
const apply=()=>{{const parent=document.head||document.documentElement;if(!parent)return;\
let style=document.getElementById('__bobs_custom_css');\
if(!style){{style=document.createElement('style');style.id='__bobs_custom_css';}}\
style.textContent=window.__bobsCustomCss;parent.appendChild(style);}};\
apply();document.addEventListener('DOMContentLoaded',apply,{{once:true}});\
window.addEventListener('load',apply,{{once:true}});}})()",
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

fn alpha_counts(image: &RgbaImage) -> Vec<u8> {
    let (transparent, translucent) = image.pixels().fold(
        (0u64, 0u64),
        |(transparent, translucent), pixel| match pixel.0[3] {
            0 => (transparent + 1, translucent),
            u8::MAX => (transparent, translucent),
            _ => (transparent, translucent + 1),
        },
    );
    [transparent.to_ne_bytes(), translucent.to_ne_bytes()].concat()
}

struct Page {
    webview: WebView,
    content: Rc<UserContentManager>,
    context: Rc<SoftwareRenderingContext>,
    refresh: Rc<HostRefreshDriver>,
    events: Rc<PageEvents>,
    css_script: Option<Rc<UserScript>>,
    css: String,
    muted: bool,
    suspended: bool,
    pacer: FramePacer,
    granted_ns: Option<u64>,
    surfaces: SurfaceRing,
    last_image: Option<RgbaImage>,
}

impl Page {
    fn open(
        servo: &Servo,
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
        let events = Rc::new(PageEvents {
            mailbox,
            address: RefCell::new(url.to_string()),
            frame_ready: Cell::new(false),
            loading: Cell::new(false),
            just_loaded: Cell::new(false),
            crashed: Cell::new(false),
        });
        events.begin_load();
        let webview = WebViewBuilder::new(servo, context.clone())
            .url(url)
            .delegate(events.clone())
            .user_content_manager(content.clone())
            .build();
        Some(Self {
            webview,
            content,
            context,
            refresh,
            events,
            css_script: None,
            css: String::new(),
            muted: false,
            suspended: false,
            pacer: FramePacer::new(frames_per_second),
            granted_ns: None,
            surfaces: SurfaceRing::new(size.width, size.height),
            last_image: None,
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
                if let Some(image) = &self.last_image {
                    let counts = alpha_counts(image);
                    lock(&self.events.mailbox)
                        .states
                        .push((abi::WEB_STATE_ALPHA, counts));
                }
            }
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
        if suspended == self.suspended {
            return;
        }
        self.suspended = suspended;
        self.granted_ns = None;
        self.pacer.reset();
        self.run(visibility_script(!suspended));
        if suspended {
            self.webview.hide();
            self.events.report(abi::WEB_STATE_SUSPENDED);
        } else {
            self.webview.show();
            self.events.frame_ready.set(true);
            self.events.report(abi::WEB_STATE_READY);
        }
    }

    fn tick(&mut self, target_ns: u64) {
        if !self.suspended && self.pacer.is_due(target_ns) {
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
        if self.suspended || !self.events.frame_ready.get() {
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
        if let Some(surface) = self.surfaces.advance() {
            if surface.upload_rgba(image.as_raw()) {
                lock(&self.events.mailbox).frame = Some((surface, pts_ns));
            }
        }
        self.last_image = Some(image);
    }
}

#[cfg(test)]
mod tests;
