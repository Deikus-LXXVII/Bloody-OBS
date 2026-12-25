use crate::abi::{self, BhInput};
use crate::input::InputKind;
use crate::process::BrowserProcess;
use crate::surface::{FrameMailbox, SharedSurface};
use crate::websocket::{self, Endpoint, Incoming, SocketReader};
use serde_json::Value;
use session::Session;
use std::collections::VecDeque;
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::ChildStderr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

mod session;

const LAUNCH_TIMEOUT: Duration = Duration::from_secs(20);

pub struct ViewSpec {
    pub executable: PathBuf,
    pub width: u32,
    pub height: u32,
    pub frames_per_second: u32,
    pub url: String,
}

pub enum Request {
    Reload,
    Navigate(String),
    SetCss(String),
    EvaluateScript(String),
    SetMuted(bool),
    SetSuspended(bool),
    ProbeAlpha,
    Input(InputKind, BhInput),
    Close,
}

impl Request {
    pub fn parse(op: u32, argument: &[u8]) -> Option<Self> {
        let text = || std::str::from_utf8(argument).ok().map(str::to_owned);
        let switch = || match argument {
            [0] => Some(false),
            [1] => Some(true),
            _ => None,
        };
        match op {
            abi::WEB_CMD_RELOAD => Some(Self::Reload),
            abi::WEB_CMD_NAVIGATE => text().filter(|url| !url.is_empty()).map(Self::Navigate),
            abi::WEB_CMD_SET_CSS => text().map(Self::SetCss),
            abi::WEB_CMD_EVAL_JS => text().map(Self::EvaluateScript),
            abi::WEB_CMD_SET_MUTED => switch().map(Self::SetMuted),
            abi::WEB_CMD_SET_SUSPENDED => switch().map(Self::SetSuspended),
            abi::WEB_CMD_PROBE_ALPHA => Some(Self::ProbeAlpha),
            _ => None,
        }
    }

    fn restarts(&self) -> bool {
        matches!(self, Self::Reload | Self::Navigate(_))
    }
}

enum Signal {
    Request(Request),
    Endpoint(u64, Endpoint),
    Protocol(u64, Value),
    Ping(u64, Vec<u8>),
    Disconnected(u64),
}

enum End {
    Closed,
    Lost(String),
}

fn lost(reason: impl std::fmt::Display) -> End {
    End::Lost(reason.to_string())
}

pub struct State {
    pub code: u32,
    pub detail: Vec<u8>,
    ends_session: bool,
}

#[derive(Default)]
struct Shared {
    browser: Mutex<Option<BrowserProcess>>,
    closing: AtomicBool,
    frames: FrameMailbox,
}

impl Shared {
    fn browser(&self) -> MutexGuard<'_, Option<BrowserProcess>> {
        self.browser.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn stop_browser(&self) {
        let running = self.browser().take();
        drop(running);
    }
}

pub struct View {
    shared: Arc<Shared>,
    inbox: Sender<Signal>,
    states: Receiver<State>,
    dead: AtomicBool,
    worker: Option<JoinHandle<()>>,
}

impl View {
    pub fn open(spec: ViewSpec) -> Option<Self> {
        let shared = Arc::new(Shared::default());
        let (inbox, signals) = mpsc::channel();
        let (reports, states) = mpsc::channel();
        let worker = Worker {
            url: spec.url.clone(),
            spec,
            shared: Arc::clone(&shared),
            signals,
            sender: inbox.clone(),
            states: reports,
            backlog: VecDeque::new(),
            css: String::new(),
            muted: false,
            suspended: false,
            generation: 0,
        };
        let worker = thread::Builder::new()
            .name("bloody-chrome-view".to_owned())
            .spawn(move || worker.run())
            .ok()?;
        Some(Self {
            shared,
            inbox,
            states,
            dead: AtomicBool::new(false),
            worker: Some(worker),
        })
    }

    pub fn request(&self, request: Request) -> bool {
        let was_dead = self.dead.load(Ordering::Acquire);
        if was_dead
            && (!request.restarts() || self.worker.as_ref().is_none_or(JoinHandle::is_finished))
        {
            return false;
        }
        let delivered = self.inbox.send(Signal::Request(request)).is_ok();
        if !delivered {
            self.dead.store(true, Ordering::Release);
        } else if was_dead {
            self.dead.store(false, Ordering::Release);
        }
        delivered
    }

    pub fn drain(&self, states: &mut Vec<State>) -> (Option<Arc<SharedSurface>>, bool) {
        let frame = self.shared.frames.take();
        for state in self.states.try_iter() {
            if state.ends_session {
                self.dead.store(true, Ordering::Release);
            } else if state.code == abi::WEB_STATE_LOADING {
                self.dead.store(false, Ordering::Release);
            }
            states.push(state);
        }
        (frame, !self.dead.load(Ordering::Acquire))
    }
}

impl Drop for View {
    fn drop(&mut self) {
        self.shared.closing.store(true, Ordering::Release);
        self.shared.stop_browser();
        let _worker_already_gone = self.inbox.send(Signal::Request(Request::Close));
        if let Some(worker) = self.worker.take() {
            if worker.join().is_err() {
                eprintln!("bloody_chrome_bridge: a view worker panicked");
            }
        }
        self.shared.stop_browser();
    }
}

struct Worker {
    spec: ViewSpec,
    shared: Arc<Shared>,
    signals: Receiver<Signal>,
    sender: Sender<Signal>,
    states: Sender<State>,
    backlog: VecDeque<Signal>,
    url: String,
    css: String,
    muted: bool,
    suspended: bool,
    generation: u64,
}

impl Worker {
    fn run(mut self) {
        loop {
            self.generation += 1;
            self.report_address(abi::WEB_STATE_LOADING);
            let (code, end) = match Session::start(&mut self) {
                Ok(mut session) => (abi::WEB_STATE_CRASHED, session.serve()),
                Err(end) => (abi::WEB_STATE_FAILED, end),
            };
            self.shared.stop_browser();
            self.shared.frames.take();
            let End::Lost(reason) = end else { return };
            if self.shared.closing.load(Ordering::Acquire) {
                return;
            }
            eprintln!("bloody_chrome_bridge: {reason}");
            let detail = if code == abi::WEB_STATE_FAILED {
                reason
            } else {
                self.url.clone()
            };
            self.send_state(code, detail.into_bytes(), true);
            if !self.await_restart() {
                return;
            }
        }
    }

    fn report(&self, code: u32, detail: Vec<u8>) {
        self.send_state(code, detail, false);
    }

    fn send_state(&self, code: u32, detail: Vec<u8>, ends_session: bool) {
        let _view_already_closed = self.states.send(State {
            code,
            detail,
            ends_session,
        });
    }

    fn report_address(&self, code: u32) {
        self.report(code, self.url.clone().into_bytes());
    }

    fn receive(&mut self, deadline: Instant) -> Result<Option<Signal>, End> {
        let wait = deadline.saturating_duration_since(Instant::now());
        match self.signals.recv_timeout(wait) {
            Ok(Signal::Disconnected(generation)) if generation == self.generation => {
                Err(lost("the browser connection closed"))
            }
            Ok(Signal::Request(Request::Close)) | Err(RecvTimeoutError::Disconnected) => {
                Err(End::Closed)
            }
            Ok(signal) => Ok(Some(signal)),
            Err(RecvTimeoutError::Timeout) => Ok(None),
        }
    }

    fn launch(&self) -> Result<ChildStderr, End> {
        let mut slot = self.shared.browser();
        if self.shared.closing.load(Ordering::Acquire) {
            return Err(End::Closed);
        }
        let (process, stderr) = BrowserProcess::launch(&self.spec.executable)
            .map_err(|error| lost(format!("could not launch the browser: {error}")))?;
        *slot = Some(process);
        Ok(stderr)
    }

    fn await_endpoint(&mut self) -> Result<Endpoint, End> {
        let deadline = Instant::now() + LAUNCH_TIMEOUT;
        loop {
            match self.receive(deadline)? {
                Some(Signal::Endpoint(generation, endpoint)) if generation == self.generation => {
                    return Ok(endpoint);
                }
                Some(signal) => self.backlog.push_back(signal),
                None => return Err(lost("the browser did not open its DevTools port")),
            }
        }
    }

    fn connect(&mut self) -> Result<(websocket::MessageWriter, JoinHandle<()>), End> {
        let stderr = self.launch()?;
        let generation = self.generation;
        let sender = self.sender.clone();
        spawn_named("bloody-chrome-stderr", move || {
            watch_stderr(stderr, generation, &sender);
        })?;
        let endpoint = self.await_endpoint()?;
        let (writer, reader) = websocket::connect(&endpoint)
            .map_err(|error| lost(format!("could not reach DevTools: {error}")))?;
        let sender = self.sender.clone();
        let pump = spawn_named("bloody-chrome-cdp", move || {
            pump_messages(reader, generation, &sender);
        })?;
        Ok((writer, pump))
    }

    fn await_restart(&mut self) -> bool {
        loop {
            let Some(signal) = self
                .backlog
                .pop_front()
                .or_else(|| self.signals.recv().ok())
            else {
                return false;
            };
            let Signal::Request(request) = signal else {
                continue;
            };
            match request {
                Request::Close => return false,
                Request::Reload => return true,
                Request::Navigate(url) => {
                    self.url = url;
                    return true;
                }
                Request::SetCss(css) => self.css = css,
                Request::SetMuted(muted) => self.muted = muted,
                Request::SetSuspended(suspended) => self.suspended = suspended,
                Request::EvaluateScript(_) | Request::ProbeAlpha | Request::Input(..) => {}
            }
        }
    }
}

fn spawn_named(name: &str, body: impl FnOnce() + Send + 'static) -> Result<JoinHandle<()>, End> {
    thread::Builder::new()
        .name(name.to_owned())
        .spawn(body)
        .map_err(|error| lost(format!("could not start a thread: {error}")))
}

fn watch_stderr(stderr: ChildStderr, generation: u64, sender: &Sender<Signal>) {
    let mut announced = false;
    for line in BufReader::new(stderr).split(b'\n') {
        let Ok(line) = line else { break };
        if announced {
            continue;
        }
        if let Some(endpoint) = Endpoint::parse(&String::from_utf8_lossy(&line)) {
            announced = sender.send(Signal::Endpoint(generation, endpoint)).is_ok();
        }
    }
    if !announced {
        let _view_already_closed = sender.send(Signal::Disconnected(generation));
    }
}

fn pump_messages(mut reader: SocketReader, generation: u64, sender: &Sender<Signal>) {
    loop {
        let signal = match reader.next_message() {
            Ok(Incoming::Text(bytes)) => match serde_json::from_slice(&bytes) {
                Ok(message) => Signal::Protocol(generation, message),
                Err(_) => continue,
            },
            Ok(Incoming::Ping(payload)) => Signal::Ping(generation, payload),
            Ok(Incoming::Closed) | Err(_) => break,
        };
        if sender.send(signal).is_err() {
            return;
        }
    }
    let _view_already_closed = sender.send(Signal::Disconnected(generation));
}
