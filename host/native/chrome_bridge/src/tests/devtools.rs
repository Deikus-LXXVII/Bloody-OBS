use crate::browser::BrowserHub;
use crate::view::{State, View, ViewSpec};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

pub const PAGE_TARGET: &str = "target-2";
pub const PAGE_SESSION: &str = "session-target-2";
pub const SIDE: u32 = 16;

const WAIT_LIMIT: Duration = Duration::from_secs(10);
const OPCODE_TEXT: u8 = 0x1;
const OPCODE_PING: u8 = 0x9;
const OPCODE_PONG: u8 = 0xA;

pub enum Received {
    Command(Value),
    Pong(Vec<u8>),
}

impl Received {
    pub fn command(&self, method: &str) -> Option<&Value> {
        match self {
            Self::Command(command) if command["method"] == method => Some(command),
            _ => None,
        }
    }

    pub fn page_command(&self, method: &str) -> Option<&Value> {
        self.command(method)
            .filter(|command| command["sessionId"] == PAGE_SESSION)
    }
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::new();
    for group in bytes.chunks(3) {
        let mut padded = [0; 3];
        padded[..group.len()].copy_from_slice(group);
        let bits = u32::from_be_bytes([0, padded[0], padded[1], padded[2]]);
        for index in 0..4 {
            if index <= group.len() {
                let sextet = (bits >> (18 - 6 * index)) & 63;
                text.push(char::from(ALPHABET[sextet as usize]));
            } else {
                text.push('=');
            }
        }
    }
    text
}

fn solid_frame(side: u32, rgba: [u8; 4]) -> String {
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, side, side);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder
        .write_header()
        .and_then(|mut writer| writer.write_image_data(&rgba.repeat((side * side) as usize)))
        .expect("png");
    base64(&bytes)
}

fn server_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut frame = vec![0x80 | opcode];
    match payload.len() {
        short @ 0..=125 => frame.push(short as u8),
        medium @ 126..=0xFFFF => {
            frame.push(126);
            frame.extend((medium as u16).to_be_bytes());
        }
        long => {
            frame.push(127);
            frame.extend((long as u64).to_be_bytes());
        }
    }
    frame.extend(payload);
    frame
}

pub fn frame_event(session: &str, sequence: u32, rgba: [u8; 4]) -> Value {
    json!({
        "method": "Page.screencastFrame",
        "sessionId": session,
        "params": { "sessionId": sequence, "data": solid_frame(SIDE, rgba) },
    })
}

#[derive(Clone)]
pub struct Peer(Arc<Mutex<TcpStream>>);

impl Peer {
    fn stream(&self) -> MutexGuard<'_, TcpStream> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn write(&self, bytes: &[u8]) -> bool {
        self.stream().write_all(bytes).is_ok()
    }

    pub fn encoded(message: &Value) -> Vec<u8> {
        server_frame(OPCODE_TEXT, message.to_string().as_bytes())
    }

    pub fn send(&self, message: &Value) {
        self.write(&Self::encoded(message));
    }

    pub fn ping(&self, payload: &[u8]) {
        self.write(&server_frame(OPCODE_PING, payload));
    }

    fn answer(&self, command: &Value, key: &str, body: Value) {
        let mut reply = json!({ "id": command["id"], key: body });
        if !command["sessionId"].is_null() {
            reply["sessionId"] = command["sessionId"].clone();
        }
        self.send(&reply);
    }

    pub fn reply(&self, command: &Value, result: Value) {
        self.answer(command, "result", result);
    }

    pub fn fail(&self, command: &Value, reason: &str) {
        self.answer(
            command,
            "error",
            json!({ "code": -32000, "message": reason }),
        );
    }

    pub fn event(&self, session: &str, method: &str, params: Value) {
        self.send(&json!({ "method": method, "sessionId": session, "params": params }));
    }

    pub fn finish_loading(&self, command: &Value) {
        let session = command["sessionId"].as_str().unwrap_or_default();
        self.event(
            session,
            "Page.frameNavigated",
            json!({ "frame": { "id": target_of(session), "url": command["params"]["url"] } }),
        );
        self.event(session, "Page.loadEventFired", json!({}));
    }

    pub fn hang_up(&self) {
        let _already_closed = self.stream().shutdown(Shutdown::Both);
    }
}

fn target_of(session: &str) -> &str {
    session.strip_prefix("session-").unwrap_or_default()
}

pub fn is_real_navigation(command: &Value) -> bool {
    command["method"] == "Page.navigate"
        && command["params"]["url"]
            .as_str()
            .is_some_and(|url| !url.starts_with("data:"))
}

#[derive(Default)]
struct Created {
    targets: u32,
    contexts: u32,
}

fn behave_like_a_browser(peer: &Peer, command: &Value, created: &mut Created) {
    let params = &command["params"];
    match command["method"].as_str().unwrap_or_default() {
        "Target.getTargets" => peer.reply(command, json!({ "targetInfos": [] })),
        "Target.createTarget" => {
            created.targets += 1;
            let target = format!("target-{}", created.targets);
            peer.reply(command, json!({ "targetId": target }));
        }
        "Target.createBrowserContext" => {
            created.contexts += 1;
            let context = format!("context-{}", created.contexts);
            peer.reply(command, json!({ "browserContextId": context }));
        }
        "Target.attachToTarget" => {
            let target = params["targetId"].as_str().unwrap_or_default();
            peer.reply(command, json!({ "sessionId": format!("session-{target}") }));
        }
        "Page.addScriptToEvaluateOnNewDocument" => {
            peer.reply(command, json!({ "identifier": "script" }));
        }
        "Page.navigate" if is_real_navigation(command) => {
            peer.reply(
                command,
                json!({
                    "frameId": target_of(command["sessionId"].as_str().unwrap_or_default()),
                    "loaderId": "loader",
                }),
            );
            peer.finish_loading(command);
        }
        "Page.navigate" => {
            peer.reply(command, json!({ "frameId": "calibration" }));
            let session = command["sessionId"].as_str().unwrap_or_default();
            peer.send(&frame_event(session, 1, [128; 4]));
        }
        _ => peer.reply(command, json!({})),
    }
}

fn read_client_frame(source: &mut impl Read) -> io::Result<(u8, Vec<u8>)> {
    let mut header = [0; 2];
    source.read_exact(&mut header)?;
    let length = match header[1] & 0x7F {
        126 => {
            let mut bytes = [0; 2];
            source.read_exact(&mut bytes)?;
            u64::from(u16::from_be_bytes(bytes))
        }
        127 => {
            let mut bytes = [0; 8];
            source.read_exact(&mut bytes)?;
            u64::from_be_bytes(bytes)
        }
        short => u64::from(short),
    };
    let mut mask = [0; 4];
    source.read_exact(&mut mask)?;
    let mut payload = vec![0; length as usize];
    source.read_exact(&mut payload)?;
    for (byte, key) in payload.iter_mut().zip(mask.iter().cycle()) {
        *byte ^= key;
    }
    Ok((header[0] & 0x0F, payload))
}

#[derive(Default)]
struct Log {
    received: Mutex<Vec<Received>>,
    grew: Condvar,
}

static NEXT_SCRIPT: AtomicU64 = AtomicU64::new(1);

pub struct FakeBrowser {
    executable: PathBuf,
    log: Arc<Log>,
    peer: Arc<Mutex<Option<Peer>>>,
    port: u16,
    stopping: Arc<AtomicBool>,
    server: Option<JoinHandle<()>>,
    pub hub: Arc<BrowserHub>,
}

impl FakeBrowser {
    pub fn start(mut behave: impl FnMut(&Peer, &Received) -> bool + Send + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("address").port();
        let executable = std::env::temp_dir().join(format!(
            "bobs-fake-browser-{}-{}",
            std::process::id(),
            NEXT_SCRIPT.fetch_add(1, Ordering::Relaxed)
        ));
        let script = format!(
            "#!/bin/sh\necho 'DevTools listening on ws://127.0.0.1:{port}/devtools/browser/fake' >&2\nexec sleep 60\n"
        );
        std::fs::write(&executable, script).expect("script");
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700))
            .expect("mode");
        let log = Arc::new(Log::default());
        let peer = Arc::new(Mutex::new(None));
        let (server_log, server_peer) = (Arc::clone(&log), Arc::clone(&peer));
        let stopping = Arc::new(AtomicBool::new(false));
        let stop = Arc::clone(&stopping);
        let mut serve = move |stream: TcpStream| {
            stream
                .set_write_timeout(Some(WAIT_LIMIT))
                .expect("write timeout");
            let writer = Peer(Arc::new(Mutex::new(stream.try_clone().expect("clone"))));
            let mut source = BufReader::new(stream);
            let mut line = String::new();
            while line != "\r\n" {
                line.clear();
                if source.read_line(&mut line).expect("upgrade request") == 0 {
                    return;
                }
            }
            writer.write(b"HTTP/1.1 101 Switching Protocols\r\n\r\n");
            *server_peer.lock().unwrap_or_else(PoisonError::into_inner) = Some(writer.clone());
            let mut created = Created::default();
            while let Ok((opcode, payload)) = read_client_frame(&mut source) {
                let received = match opcode {
                    OPCODE_TEXT => Received::Command(
                        serde_json::from_slice(&payload).expect("command is JSON"),
                    ),
                    OPCODE_PONG => Received::Pong(payload),
                    _ => continue,
                };
                if !behave(&writer, &received) {
                    if let Received::Command(command) = &received {
                        behave_like_a_browser(&writer, command, &mut created);
                    }
                }
                server_log
                    .received
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push(received);
                server_log.grew.notify_all();
            }
        };
        let server = thread::spawn(move || {
            for stream in listener.incoming() {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                serve(stream.expect("accept"));
            }
        });
        Self {
            executable,
            log,
            peer,
            port,
            stopping,
            server: Some(server),
            hub: Arc::default(),
        }
    }

    pub fn open_view(&self) -> View {
        self.open_paced_view(60)
    }

    pub fn open_paced_view(&self, frames_per_second: u32) -> View {
        let spec = ViewSpec {
            executable: self.executable.clone(),
            width: SIDE,
            height: SIDE,
            frames_per_second,
            url: "http://fake.invalid/".to_owned(),
        };
        View::open(spec, &self.hub).expect("view")
    }

    pub fn peer(&self) -> Peer {
        self.peer
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
            .expect("the view has connected")
    }

    pub fn count(&self, matches: impl Fn(&Received) -> bool) -> usize {
        self.log
            .received
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .filter(|received| matches(received))
            .count()
    }

    pub fn wait_for(&self, what: &str, times: usize, matches: impl Fn(&Received) -> bool) {
        let received = self
            .log
            .received
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let (_received, timeout) = self
            .log
            .grew
            .wait_timeout_while(received, WAIT_LIMIT, |received| {
                received.iter().filter(|entry| matches(entry)).count() < times
            })
            .unwrap_or_else(PoisonError::into_inner);
        assert!(!timeout.timed_out(), "the browser never received {what}");
    }

    pub fn wait_for_navigation(&self, times: usize) {
        self.wait_for("a page navigation", times, |received| {
            matches!(received, Received::Command(command) if is_real_navigation(command))
        });
    }

    pub fn wait_for_pong(&self, expected: &[u8]) {
        self.wait_for(
            "a pong",
            1,
            |received| matches!(received, Received::Pong(payload) if payload == expected),
        );
    }

    pub fn sync(&self) {
        self.sync_page(PAGE_SESSION);
    }

    pub fn sync_page(&self, session: &str) {
        let answers = |received: &Received| {
            received
                .command("Page.handleJavaScriptDialog")
                .is_some_and(|command| command["sessionId"] == session)
        };
        let answered = self.count(answers);
        self.peer()
            .event(session, "Page.javascriptDialogOpening", json!({}));
        self.wait_for("an answer from the view", answered + 1, answers);
    }
}

impl Drop for FakeBrowser {
    fn drop(&mut self) {
        if let Some(peer) = self
            .peer
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        {
            peer.hang_up();
        }
        self.hub.shutdown();
        self.stopping.store(true, Ordering::Release);
        let _wake = TcpStream::connect(("127.0.0.1", self.port));
        if let Some(server) = self.server.take() {
            let _test_already_failed = server.join();
        }
        let _already_removed = std::fs::remove_file(&self.executable);
    }
}

pub fn drain_codes(view: &View, states: &mut Vec<State>) -> Vec<u32> {
    view.drain(states);
    states.iter().map(|state| state.code).collect()
}

pub fn eventually<T>(what: &str, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + WAIT_LIMIT;
    loop {
        if let Some(found) = probe() {
            return found;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(2));
    }
}
