use crate::cdp::{self, lost, Addressed, Client, End, Message};
use crate::image::AlphaEncoding;
use crate::process::BrowserProcess;
use crate::websocket::{self, Disconnector, Endpoint, Incoming, MessageWriter, SocketReader};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::process::ChildStderr;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

mod calibration;

const LAUNCH_TIMEOUT: Duration = Duration::from_secs(20);
const SUPERVISOR: RouteId = 0;
const MAXIMUM_CALL_ID: u64 = i32::MAX as u64;
const CONNECTION_CLOSED: &str = "the browser connection closed";

type RouteId = u64;
type Subscriber = Box<dyn Fn(BrowserEvent) + Send>;

pub enum BrowserEvent {
    Ready,
    Message(Message),
    Lost(String),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Launching,
    Ready,
    Closed,
}

struct PendingCall {
    route: RouteId,
    creates_context: bool,
}

struct Routes {
    phase: Phase,
    last_route: RouteId,
    last_call: u64,
    subscribers: HashMap<RouteId, Subscriber>,
    sessions: HashMap<String, RouteId>,
    calls: HashMap<u64, PendingCall>,
    contexts: HashMap<RouteId, String>,
    spare_target: Option<String>,
}

enum Outgoing {
    Text(String),
    Pong(Vec<u8>),
    Stop,
}

enum Signal {
    Endpoint(Endpoint),
    Message(Message),
    Disconnected,
    Stop,
}

struct Browser {
    routes: Mutex<Routes>,
    encoding: OnceLock<AlphaEncoding>,
    outgoing: Sender<Outgoing>,
    supervisor: Sender<Signal>,
}

impl Browser {
    fn routes(&self) -> MutexGuard<'_, Routes> {
        self.routes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn subscribe(&self, subscriber: Subscriber) -> Result<RouteId, Subscriber> {
        let mut routes = self.routes();
        match routes.phase {
            Phase::Closed => return Err(subscriber),
            Phase::Ready => subscriber(BrowserEvent::Ready),
            Phase::Launching => {}
        }
        routes.last_route += 1;
        let route = routes.last_route;
        routes.subscribers.insert(route, subscriber);
        Ok(route)
    }

    fn unsubscribe(&self, route: RouteId) -> bool {
        let (context, abandoned) = {
            let mut routes = self.routes();
            routes.subscribers.remove(&route);
            routes.sessions.retain(|_, owner| *owner != route);
            (
                routes.contexts.remove(&route),
                routes.subscribers.is_empty(),
            )
        };
        if let Some(context) = context {
            self.dispose_context(&context);
        }
        abandoned
    }

    fn dispose_context(&self, context: &str) {
        let params = json!({ "browserContextId": context });
        self.send(SUPERVISOR, None, cdp::DISPOSE_CONTEXT, params);
    }

    fn close_spare_target(&self) {
        let spare = self.routes().spare_target.take();
        if let Some(target) = spare {
            let params = json!({ "targetId": target });
            self.send(SUPERVISOR, None, "Target.closeTarget", params);
        }
    }

    fn send(&self, route: RouteId, session: Option<&str>, method: &str, params: Value) -> u64 {
        let id = {
            let mut routes = self.routes();
            routes.last_call = routes.last_call % MAXIMUM_CALL_ID + 1;
            let id = routes.last_call;
            let call = PendingCall {
                route,
                creates_context: method == cdp::CREATE_CONTEXT,
            };
            routes.calls.insert(id, call);
            id
        };
        let mut message = json!({ "id": id, "method": method, "params": params });
        if let Some(session) = session {
            message["sessionId"] = json!(session);
        }
        let _connection_already_closed = self.outgoing.send(Outgoing::Text(message.to_string()));
        id
    }

    fn dispatch(&self, Addressed { session, message }: Addressed) {
        let mut orphaned_context = None;
        {
            let mut routes = self.routes();
            let route = match &message {
                Message::Reply { id, body } => {
                    let Some(call) = routes.calls.remove(id) else {
                        return;
                    };
                    if call.creates_context {
                        if let Some(context) = cdp::created_context(body) {
                            if routes.subscribers.contains_key(&call.route) {
                                routes.contexts.insert(call.route, context);
                            } else {
                                orphaned_context = Some(context);
                            }
                        }
                    }
                    Some(call.route)
                }
                Message::Event { method, params } if method == cdp::DETACHED => params["sessionId"]
                    .as_str()
                    .and_then(|detached| routes.sessions.get(detached).copied()),
                Message::Event { .. } | Message::Frame(_) => {
                    session.and_then(|session| routes.sessions.get(&session).copied())
                }
            };
            match route {
                Some(SUPERVISOR) => {
                    let _supervisor_already_stopped =
                        self.supervisor.send(Signal::Message(message));
                }
                Some(route) => {
                    if let Some(subscriber) = routes.subscribers.get(&route) {
                        subscriber(BrowserEvent::Message(message));
                    }
                }
                None => {}
            }
        }
        if let Some(context) = orphaned_context {
            self.dispose_context(&context);
        }
    }

    fn become_ready(&self, encoding: AlphaEncoding, spare_target: String) {
        self.encoding.get_or_init(|| encoding);
        let mut routes = self.routes();
        if routes.phase != Phase::Launching {
            return;
        }
        routes.spare_target = Some(spare_target);
        routes.phase = Phase::Ready;
        for subscriber in routes.subscribers.values() {
            subscriber(BrowserEvent::Ready);
        }
    }

    fn refuse_subscribers(&self) {
        self.routes().phase = Phase::Closed;
    }

    fn report_lost(&self, reason: &str) {
        for subscriber in self.routes().subscribers.values() {
            subscriber(BrowserEvent::Lost(reason.to_owned()));
        }
    }

    fn stop(&self) {
        self.refuse_subscribers();
        let _already_stopped = self.supervisor.send(Signal::Stop);
    }
}

#[derive(Default)]
struct HubState {
    current: Option<Arc<Browser>>,
    supervisors: Vec<JoinHandle<()>>,
}

#[derive(Default)]
pub struct BrowserHub {
    state: Mutex<HubState>,
}

impl BrowserHub {
    fn state(&self) -> MutexGuard<'_, HubState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn lease(
        self: &Arc<Self>,
        executable: &Path,
        subscriber: impl Fn(BrowserEvent) + Send + 'static,
    ) -> Result<Lease, End> {
        let mut state = self.state();
        state
            .supervisors
            .retain(|supervisor| !supervisor.is_finished());
        let mut subscriber: Subscriber = Box::new(subscriber);
        if let Some(browser) = state.current.clone() {
            match browser.subscribe(subscriber) {
                Ok(route) => return Ok(self.lease_of(browser, route)),
                Err(refused) => subscriber = refused,
            }
        }
        let (browser, supervisor) = Supervisor::prepare(executable.to_owned());
        let route = browser
            .subscribe(subscriber)
            .map_err(|_| lost(CONNECTION_CLOSED))?;
        let supervisor = spawn_named("bloody-chrome-browser", move || supervisor.run())?;
        state.supervisors.push(supervisor);
        state.current = Some(Arc::clone(&browser));
        Ok(self.lease_of(browser, route))
    }

    fn lease_of(self: &Arc<Self>, browser: Arc<Browser>, route: RouteId) -> Lease {
        Lease {
            hub: Arc::clone(self),
            browser,
            route,
        }
    }

    fn release(&self, browser: &Arc<Browser>, route: RouteId) {
        let mut state = self.state();
        if !browser.unsubscribe(route) {
            return;
        }
        browser.stop();
        if state
            .current
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, browser))
        {
            state.current = None;
        }
    }

    pub fn shutdown(&self) {
        if let Some(browser) = self.state().current.take() {
            browser.stop();
        }
        let supervisors = std::mem::take(&mut self.state().supervisors);
        join_all(supervisors);
    }

    #[cfg(test)]
    pub fn await_reaped(&self) {
        let reaping = {
            let mut state = self.state();
            if state.current.is_some() {
                return;
            }
            std::mem::take(&mut state.supervisors)
        };
        join_all(reaping);
    }
}

fn join_all(threads: impl IntoIterator<Item = JoinHandle<()>>) {
    for thread in threads {
        if thread.join().is_err() {
            eprintln!("bloody_chrome_bridge: a browser thread panicked");
        }
    }
}

pub struct Lease {
    hub: Arc<BrowserHub>,
    browser: Arc<Browser>,
    route: RouteId,
}

impl Lease {
    pub fn send(&self, session: Option<&str>, method: &str, params: Value) -> u64 {
        self.browser.send(self.route, session, method, params)
    }

    pub fn receive_session(&self, session: &str) {
        self.browser
            .routes()
            .sessions
            .insert(session.to_owned(), self.route);
    }

    pub fn close_spare_target(&self) {
        self.browser.close_spare_target();
    }

    pub fn encoding(&self) -> AlphaEncoding {
        self.browser
            .encoding
            .get()
            .copied()
            .unwrap_or(AlphaEncoding::Premultiplied)
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.hub.release(&self.browser, self.route);
    }
}

#[derive(Default)]
struct Connection {
    socket: Option<Disconnector>,
    process: Option<BrowserProcess>,
    pumps: Vec<JoinHandle<()>>,
}

struct Supervisor {
    browser: Arc<Browser>,
    executable: PathBuf,
    signals: Receiver<Signal>,
    outgoing: Option<Receiver<Outgoing>>,
}

impl Supervisor {
    fn prepare(executable: PathBuf) -> (Arc<Browser>, Self) {
        let (supervisor, signals) = mpsc::channel();
        let (outgoing, outgoing_messages) = mpsc::channel();
        let browser = Arc::new(Browser {
            routes: Mutex::new(Routes {
                phase: Phase::Launching,
                last_route: SUPERVISOR,
                last_call: 0,
                subscribers: HashMap::new(),
                sessions: HashMap::new(),
                calls: HashMap::new(),
                contexts: HashMap::new(),
                spare_target: None,
            }),
            encoding: OnceLock::new(),
            outgoing,
            supervisor,
        });
        let supervisor = Self {
            browser: Arc::clone(&browser),
            executable,
            signals,
            outgoing: Some(outgoing_messages),
        };
        (browser, supervisor)
    }

    fn run(mut self) {
        let mut connection = Connection::default();
        let ended = catch_unwind(AssertUnwindSafe(|| self.operate(&mut connection)));
        self.browser.refuse_subscribers();
        let _writer_already_stopped = self.browser.outgoing.send(Outgoing::Stop);
        if let Some(socket) = connection.socket {
            socket.disconnect();
        }
        drop(connection.process);
        join_all(connection.pumps);
        self.browser.report_lost(&match ended {
            Ok(End::Lost(reason)) => reason,
            Ok(End::Closed) => CONNECTION_CLOSED.to_owned(),
            Err(_) => "the browser supervisor panicked".to_owned(),
        });
    }

    fn operate(&mut self, connection: &mut Connection) -> End {
        if let Err(end) = self.start(connection) {
            return end;
        }
        loop {
            if let Err(end) = self.receive(None) {
                return end;
            }
        }
    }

    fn start(&mut self, connection: &mut Connection) -> Result<(), End> {
        if matches!(self.signals.try_recv(), Ok(Signal::Stop)) {
            return Err(End::Closed);
        }
        let (process, stderr) = BrowserProcess::launch(&self.executable)
            .map_err(|error| lost(format!("could not launch the browser: {error}")))?;
        connection.process = Some(process);
        let supervisor = self.browser.supervisor.clone();
        spawn_named("bloody-chrome-stderr", move || {
            watch_stderr(stderr, &supervisor);
        })?;
        let endpoint = self.await_endpoint()?;
        let (writer, reader) = websocket::connect(&endpoint)
            .map_err(|error| lost(format!("could not reach DevTools: {error}")))?;
        connection.socket = Some(writer.disconnector().map_err(lost)?);
        let outgoing = self
            .outgoing
            .take()
            .ok_or_else(|| lost("the browser was already connected"))?;
        let supervisor = self.browser.supervisor.clone();
        connection
            .pumps
            .push(spawn_named("bloody-chrome-send", move || {
                write_messages(writer, &outgoing);
                let _supervisor_already_stopped = supervisor.send(Signal::Disconnected);
            })?);
        let browser = Arc::clone(&self.browser);
        connection
            .pumps
            .push(spawn_named("bloody-chrome-cdp", move || {
                let pumped = catch_unwind(AssertUnwindSafe(|| read_messages(reader, &browser)));
                if pumped.is_err() {
                    eprintln!("bloody_chrome_bridge: the DevTools reader panicked");
                }
                let _supervisor_already_stopped = browser.supervisor.send(Signal::Disconnected);
            })?);
        let (encoding, spare_target) = self.calibrate()?;
        self.browser.become_ready(encoding, spare_target);
        Ok(())
    }

    fn receive(&mut self, deadline: Option<Instant>) -> Result<Option<Signal>, End> {
        let received = match deadline {
            Some(deadline) => self
                .signals
                .recv_timeout(deadline.saturating_duration_since(Instant::now())),
            None => self
                .signals
                .recv()
                .map_err(|_| RecvTimeoutError::Disconnected),
        };
        match received {
            Ok(Signal::Disconnected) => Err(lost(CONNECTION_CLOSED)),
            Ok(Signal::Stop) | Err(RecvTimeoutError::Disconnected) => Err(End::Closed),
            Ok(signal) => Ok(Some(signal)),
            Err(RecvTimeoutError::Timeout) => Ok(None),
        }
    }

    fn await_endpoint(&mut self) -> Result<Endpoint, End> {
        let deadline = Instant::now() + LAUNCH_TIMEOUT;
        loop {
            match self.receive(Some(deadline))? {
                Some(Signal::Endpoint(endpoint)) => return Ok(endpoint),
                Some(_) => {}
                None => return Err(lost("the browser did not open its DevTools port")),
            }
        }
    }
}

impl Client for Supervisor {
    fn send(&mut self, session: Option<&str>, method: &str, params: Value) -> u64 {
        self.browser.send(SUPERVISOR, session, method, params)
    }

    fn await_reply(&mut self, awaited: u64, deadline: Instant) -> Result<Option<Value>, End> {
        while let Some(signal) = self.receive(Some(deadline))? {
            match signal {
                Signal::Message(Message::Reply { id, body }) if id == awaited => {
                    return Ok(Some(body));
                }
                _ => {}
            }
        }
        Ok(None)
    }
}

fn spawn_named(name: &str, body: impl FnOnce() + Send + 'static) -> Result<JoinHandle<()>, End> {
    thread::Builder::new()
        .name(name.to_owned())
        .spawn(body)
        .map_err(|error| lost(format!("could not start a thread: {error}")))
}

fn watch_stderr(stderr: ChildStderr, supervisor: &Sender<Signal>) {
    let mut announced = false;
    for line in BufReader::new(stderr).split(b'\n') {
        let Ok(line) = line else { break };
        if announced {
            continue;
        }
        if let Some(endpoint) = Endpoint::parse(&String::from_utf8_lossy(&line)) {
            announced = supervisor.send(Signal::Endpoint(endpoint)).is_ok();
        }
    }
    if !announced {
        let _supervisor_already_stopped = supervisor.send(Signal::Disconnected);
    }
}

fn write_messages(mut writer: MessageWriter, outgoing: &Receiver<Outgoing>) {
    for message in outgoing {
        let written = match message {
            Outgoing::Text(text) => writer.send_text(&text),
            Outgoing::Pong(payload) => writer.send_pong(&payload),
            Outgoing::Stop => return,
        };
        if let Err(error) = written {
            eprintln!("bloody_chrome_bridge: could not write to DevTools: {error}");
            return;
        }
    }
}

fn read_messages(mut reader: SocketReader, browser: &Browser) {
    loop {
        match reader.next_message() {
            Ok(Incoming::Text(payload)) => {
                if let Some(message) = cdp::parse(payload) {
                    browser.dispatch(message);
                }
            }
            Ok(Incoming::Ping(payload)) => {
                let _connection_already_closed = browser.outgoing.send(Outgoing::Pong(payload));
            }
            Ok(Incoming::Closed) | Err(_) => return,
        }
    }
}
