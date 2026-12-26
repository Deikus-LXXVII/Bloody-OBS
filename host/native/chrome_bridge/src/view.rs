use crate::abi::{self, BhInput};
use crate::browser::{BrowserEvent, BrowserHub, Lease};
use crate::cdp::{lost, End, Message};
use crate::input::InputKind;
use crate::surface::{FrameMailbox, SharedSurface};
use session::Session;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

mod pacing;
mod session;

#[cfg(test)]
pub use pacing::CapturePacer;

const READY_TIMEOUT: Duration = Duration::from_secs(120);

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
    Browser(u64, BrowserEvent),
}

enum Inbound {
    Request(Request),
    BrowserReady,
    Message(Message),
}

pub struct State {
    pub code: u32,
    pub detail: Vec<u8>,
    ends_session: bool,
}

#[derive(Default)]
struct Shared {
    closing: AtomicBool,
    frames: FrameMailbox,
}

pub struct View {
    shared: Arc<Shared>,
    inbox: Sender<Signal>,
    states: Receiver<State>,
    dead: AtomicBool,
    worker: Option<JoinHandle<()>>,
}

impl View {
    pub fn open(spec: ViewSpec, hub: &Arc<BrowserHub>) -> Option<Self> {
        let shared = Arc::new(Shared::default());
        let (inbox, signals) = mpsc::channel();
        let (reports, states) = mpsc::channel();
        let worker = Worker {
            url: spec.url.clone(),
            spec,
            hub: Arc::clone(hub),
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
        let _worker_already_gone = self.inbox.send(Signal::Request(Request::Close));
        if let Some(worker) = self.worker.take() {
            if worker.join().is_err() {
                eprintln!("bloody_chrome_bridge: a view worker panicked");
            }
        }
    }
}

struct Worker {
    spec: ViewSpec,
    hub: Arc<BrowserHub>,
    shared: Arc<Shared>,
    signals: Receiver<Signal>,
    sender: Sender<Signal>,
    states: Sender<State>,
    backlog: VecDeque<Inbound>,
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

    fn receive(&mut self, deadline: Instant) -> Result<Option<Inbound>, End> {
        loop {
            let wait = deadline.saturating_duration_since(Instant::now());
            let (generation, event) = match self.signals.recv_timeout(wait) {
                Ok(Signal::Request(Request::Close)) | Err(RecvTimeoutError::Disconnected) => {
                    return Err(End::Closed);
                }
                Ok(Signal::Request(request)) => return Ok(Some(Inbound::Request(request))),
                Ok(Signal::Browser(generation, event)) => (generation, event),
                Err(RecvTimeoutError::Timeout) => return Ok(None),
            };
            if generation != self.generation {
                continue;
            }
            return match event {
                BrowserEvent::Ready => Ok(Some(Inbound::BrowserReady)),
                BrowserEvent::Message(message) => Ok(Some(Inbound::Message(message))),
                BrowserEvent::Lost(reason) => Err(lost(reason)),
            };
        }
    }

    fn forget_messages(&mut self) {
        self.backlog
            .retain(|inbound| matches!(inbound, Inbound::Request(_)));
    }

    fn lease_browser(&mut self) -> Result<Lease, End> {
        self.forget_messages();
        let generation = self.generation;
        let sender = self.sender.clone();
        let lease = self.hub.lease(&self.spec.executable, move |event| {
            let _view_already_closed = sender.send(Signal::Browser(generation, event));
        })?;
        let patience = Instant::now() + READY_TIMEOUT;
        loop {
            match self.receive(patience)? {
                Some(Inbound::BrowserReady) => return Ok(lease),
                Some(inbound) => self.backlog.push_back(inbound),
                None => return Err(lost("the browser did not become ready")),
            }
        }
    }

    fn await_restart(&mut self) -> bool {
        loop {
            let request = match self.backlog.pop_front() {
                Some(Inbound::Request(request)) => request,
                Some(_) => continue,
                None => match self.signals.recv() {
                    Ok(Signal::Request(request)) => request,
                    Ok(Signal::Browser(..)) => continue,
                    Err(_) => return false,
                },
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
