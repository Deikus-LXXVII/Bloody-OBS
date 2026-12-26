use super::pacing::CapturePacer;
use super::{Inbound, Request, Worker};
use crate::abi;
use crate::browser::Lease;
use crate::cdp::{lost, Client, End, Message, ScreencastFrame};
use crate::cdp::{ACKNOWLEDGE_FRAME, DETACHED, START_SCREENCAST, STOP_SCREENCAST};
use crate::image::{AlphaEncoding, FrameDecoder};
use crate::input::{self, HeldButtons};
use crate::scripts;
use crate::surface::SurfaceRing;
use serde_json::{json, Value};
use std::time::{Duration, Instant};

const IDLE_WAIT: Duration = Duration::from_secs(3600);
const MAXIMUM_SIGNALS_PER_STEP: usize = 64;

#[derive(Clone, PartialEq, Eq)]
enum LoadState {
    Loading,
    Ready,
    Failed(String),
}

pub(super) struct Session<'worker> {
    worker: &'worker mut Worker,
    lease: Lease,
    page: String,
    main_frame: String,
    encoding: AlphaEncoding,
    css_script: Option<String>,
    mute_script: Option<String>,
    navigation: Option<u64>,
    load: LoadState,
    committed: bool,
    held: HeldButtons,
    received: Option<ScreencastFrame>,
    unacknowledged: Vec<i64>,
    pacer: CapturePacer,
    decoder: FrameDecoder,
    suspended_alpha: Option<Vec<u8>>,
    unpublished: bool,
    surfaces: SurfaceRing,
    next_frame_due: Instant,
}

impl Client for Session<'_> {
    fn send(&mut self, session: Option<&str>, method: &str, params: Value) -> u64 {
        self.lease.send(session, method, params)
    }

    fn await_reply(&mut self, awaited: u64, deadline: Instant) -> Result<Option<Value>, End> {
        while let Some(inbound) = self.worker.receive(deadline)? {
            match inbound {
                Inbound::Message(Message::Reply { id, body }) if id == awaited => {
                    return Ok(Some(body));
                }
                other => self.defer(other),
            }
        }
        Ok(None)
    }
}

impl<'worker> Session<'worker> {
    pub(super) fn start(worker: &'worker mut Worker) -> Result<Self, End> {
        let lease = worker.lease_browser()?;
        let surfaces = SurfaceRing::new(worker.spec.width, worker.spec.height);
        let pacer = CapturePacer::new(worker.spec.frames_per_second);
        let mut session = Self {
            encoding: lease.encoding(),
            worker,
            lease,
            page: String::new(),
            main_frame: String::new(),
            css_script: None,
            mute_script: None,
            navigation: None,
            load: LoadState::Loading,
            committed: false,
            held: HeldButtons::default(),
            received: None,
            unacknowledged: Vec::new(),
            pacer,
            decoder: FrameDecoder::default(),
            suspended_alpha: None,
            unpublished: false,
            surfaces,
            next_frame_due: Instant::now(),
        };
        session.prepare()?;
        Ok(session)
    }

    pub(super) fn serve(&mut self) -> End {
        loop {
            if let Err(end) = self.step() {
                return end;
            }
        }
    }

    fn step(&mut self) -> Result<(), End> {
        let frame_waiting = self.received.is_some() || self.unpublished;
        let mut wake = [
            frame_waiting.then_some(self.next_frame_due),
            self.pacer.resync_due(),
        ]
        .into_iter()
        .flatten()
        .min()
        .unwrap_or_else(|| Instant::now() + IDLE_WAIT);
        for _ in 0..MAXIMUM_SIGNALS_PER_STEP {
            let Some(inbound) = self.next(wake)? else {
                break;
            };
            self.handle(inbound)?;
            wake = Instant::now();
            if wake >= self.next_frame_due {
                break;
            }
        }
        self.present();
        self.resync_after_motion();
        Ok(())
    }

    fn next(&mut self, deadline: Instant) -> Result<Option<Inbound>, End> {
        match self.worker.backlog.pop_front() {
            Some(inbound) => Ok(Some(inbound)),
            None => self.worker.receive(deadline),
        }
    }

    fn handle(&mut self, inbound: Inbound) -> Result<(), End> {
        match inbound {
            Inbound::Request(request) => self.apply(request),
            Inbound::Message(Message::Reply { id, body }) => {
                if self.navigation == Some(id) {
                    self.navigation = None;
                    self.observe_navigation(&body);
                }
                Ok(())
            }
            Inbound::Message(Message::Frame(frame)) => {
                self.accept_frame(frame);
                Ok(())
            }
            Inbound::Message(Message::Event { method, params }) => self.observe(&method, &params),
            Inbound::BrowserReady => Ok(()),
        }
    }

    fn defer(&mut self, inbound: Inbound) {
        if matches!(inbound, Inbound::Message(Message::Frame(_))) {
            if let Some(stale) = self.take_deferred_frame() {
                self.acknowledge(stale.sequence);
            }
        }
        self.worker.backlog.push_back(inbound);
    }

    fn take_deferred_frame(&mut self) -> Option<ScreencastFrame> {
        let position = self
            .worker
            .backlog
            .iter()
            .position(|inbound| matches!(inbound, Inbound::Message(Message::Frame(_))))?;
        match self.worker.backlog.remove(position) {
            Some(Inbound::Message(Message::Frame(frame))) => Some(frame),
            _ => None,
        }
    }

    fn accept_frame(&mut self, frame: ScreencastFrame) {
        if self.worker.suspended {
            return self.acknowledge(frame.sequence);
        }
        self.unacknowledged.push(frame.sequence);
        self.received = Some(frame);
        if self.pacer.observe_frame(Instant::now()) {
            self.restart_screencast();
        }
    }

    fn acknowledge(&mut self, sequence: i64) {
        self.page_send(
            ACKNOWLEDGE_FRAME,
            ScreencastFrame::acknowledgement(sequence),
        );
    }

    fn acknowledge_consumed(&mut self) {
        for sequence in std::mem::take(&mut self.unacknowledged) {
            self.acknowledge(sequence);
        }
    }

    fn page_send(&mut self, method: &str, params: Value) -> u64 {
        self.lease.send(Some(&self.page), method, params)
    }

    fn page_call(&mut self, method: &str, params: Value) -> Result<Value, End> {
        let page = self.page.clone();
        self.call(Some(&page), method, params)
    }

    fn evaluate(&mut self, script: &str) {
        let params = json!({ "expression": script, "userGesture": true });
        self.page_send("Runtime.evaluate", params);
    }

    fn prepare(&mut self) -> Result<(), End> {
        let context = self.create_context()?;
        self.main_frame = self.create_target(Some(&context))?;
        let page = self.attach(&self.main_frame.clone())?;
        self.lease.receive_session(&page);
        self.lease.close_spare_target();
        self.page.clone_from(&page);
        self.set_viewport(&page, self.worker.spec.width, self.worker.spec.height)?;
        self.page_call("Inspector.enable", json!({}))?;
        self.page_call(
            "Emulation.setFocusEmulationEnabled",
            json!({ "enabled": true }),
        )?;
        self.page_call(
            "Page.addScriptToEvaluateOnNewDocument",
            json!({ "source": scripts::OBS_STUDIO_SHIM }),
        )?;
        if !self.worker.css.is_empty() {
            self.install_css()?;
        }
        if self.worker.muted {
            self.install_mute()?;
        }
        self.worker.forget_messages();
        if !self.worker.suspended {
            self.start_screencast();
        }
        self.navigate();
        Ok(())
    }

    fn start_screencast(&mut self) {
        let params = json!({
            "format": "png",
            "maxWidth": self.worker.spec.width,
            "maxHeight": self.worker.spec.height,
            "everyNthFrame": self.pacer.every_nth_frame(),
        });
        self.page_send(START_SCREENCAST, params);
    }

    fn stop_screencast(&mut self) {
        self.acknowledge_consumed();
        self.page_send(STOP_SCREENCAST, json!({}));
    }

    fn restart_screencast(&mut self) {
        self.stop_screencast();
        self.start_screencast();
    }

    fn resync_after_motion(&mut self) {
        if self
            .pacer
            .resync_due()
            .is_some_and(|due| due <= Instant::now())
        {
            self.pacer.reset();
            self.restart_screencast();
        }
    }

    fn navigate(&mut self) {
        self.committed = false;
        let params = json!({ "url": self.worker.url });
        self.navigation = Some(self.page_send("Page.navigate", params));
    }

    fn best_effort_page_call(&mut self, method: &str, params: Value) -> Result<Option<Value>, End> {
        let page = self.page.clone();
        let reply = self.try_call(Some(&page), method, params)?;
        Ok(reply
            .map_err(|reason| eprintln!("bloody_chrome_bridge: {reason}"))
            .ok())
    }

    fn replace_document_script(
        &mut self,
        previous: Option<String>,
        source: Option<&str>,
    ) -> Result<Option<String>, End> {
        if let Some(identifier) = previous {
            self.best_effort_page_call(
                "Page.removeScriptToEvaluateOnNewDocument",
                json!({ "identifier": identifier }),
            )?;
        }
        let Some(source) = source else {
            return Ok(None);
        };
        let added = self.best_effort_page_call(
            "Page.addScriptToEvaluateOnNewDocument",
            json!({ "source": source }),
        )?;
        Ok(added.and_then(|result| result["identifier"].as_str().map(str::to_owned)))
    }

    fn install_css(&mut self) -> Result<(), End> {
        let script = scripts::custom_css(&self.worker.css);
        let previous = self.css_script.take();
        self.css_script = self.replace_document_script(previous, Some(&script))?;
        self.evaluate(&script);
        Ok(())
    }

    fn install_mute(&mut self) -> Result<(), End> {
        let script = scripts::mute(self.worker.muted);
        let previous = self.mute_script.take();
        let persistent = self.worker.muted.then_some(script.as_str());
        self.mute_script = self.replace_document_script(previous, persistent)?;
        self.evaluate(&script);
        Ok(())
    }

    fn begin_load(&mut self) {
        self.load = LoadState::Loading;
        self.committed = false;
        self.worker.report_address(abi::WEB_STATE_LOADING);
    }

    fn finish_load(&mut self) {
        if self.load != LoadState::Loading || !self.committed {
            return;
        }
        self.load = LoadState::Ready;
        self.worker.report_address(abi::WEB_STATE_READY);
    }

    fn fail_load(&mut self, reason: &str) {
        if self.load != LoadState::Loading {
            return;
        }
        self.load = LoadState::Failed(reason.to_owned());
        self.worker
            .report(abi::WEB_STATE_FAILED, reason.as_bytes().to_vec());
    }

    fn set_suspended(&mut self, suspended: bool) {
        if suspended == self.worker.suspended {
            return;
        }
        self.worker.suspended = suspended;
        self.evaluate(&scripts::visibility(!suspended));
        if suspended {
            self.stop_screencast();
            self.release_frames();
            self.worker.report_address(abi::WEB_STATE_SUSPENDED);
        } else {
            self.start_screencast();
            match &self.load {
                LoadState::Loading => self.worker.report_address(abi::WEB_STATE_LOADING),
                LoadState::Ready => self.worker.report_address(abi::WEB_STATE_READY),
                LoadState::Failed(reason) => self
                    .worker
                    .report(abi::WEB_STATE_FAILED, reason.as_bytes().to_vec()),
            }
        }
    }

    fn release_frames(&mut self) {
        self.suspended_alpha = self.alpha_counts();
        self.pacer.reset();
        self.received = None;
        self.unacknowledged = Vec::new();
        self.decoder = FrameDecoder::default();
        self.unpublished = false;
        self.surfaces.release();
        self.worker.shared.frames.take();
    }

    fn alpha_counts(&self) -> Option<Vec<u8>> {
        let spec = &self.worker.spec;
        self.decoder
            .alpha_counts(spec.width as usize, spec.height as usize)
            .or_else(|| self.suspended_alpha.clone())
    }

    fn apply(&mut self, request: Request) -> Result<(), End> {
        match request {
            Request::Reload => {
                self.begin_load();
                self.navigation = None;
                self.page_send("Page.reload", json!({}));
                Ok(())
            }
            Request::Navigate(url) => {
                self.worker.url = url;
                self.begin_load();
                self.navigate();
                Ok(())
            }
            Request::SetCss(css) => {
                self.worker.css = css;
                self.install_css()
            }
            Request::EvaluateScript(script) => {
                self.evaluate(&script);
                Ok(())
            }
            Request::SetMuted(muted) => {
                self.worker.muted = muted;
                self.install_mute()
            }
            Request::SetSuspended(suspended) => {
                self.set_suspended(suspended);
                Ok(())
            }
            Request::ProbeAlpha => {
                if let Some(counts) = self.alpha_counts() {
                    self.worker.report(abi::WEB_STATE_ALPHA, counts);
                }
                Ok(())
            }
            Request::Input(kind, event) => {
                if let Some((method, params)) = input::translate(kind, &event, &mut self.held) {
                    self.page_send(method, params);
                }
                Ok(())
            }
            Request::Close => Err(End::Closed),
        }
    }

    fn observe(&mut self, method: &str, params: &Value) -> Result<(), End> {
        let in_main_frame = params["frameId"] == self.main_frame;
        match method {
            DETACHED => return Err(lost("the page was closed")),
            "Page.frameStartedLoading" if in_main_frame && self.load != LoadState::Loading => {
                self.begin_load();
            }
            "Page.frameNavigated" if params["frame"]["id"] == self.main_frame => {
                if params["frame"]["unreachableUrl"].is_string() {
                    self.fail_load("the page could not be loaded");
                } else if let Some(url) = params["frame"]["url"].as_str() {
                    let fragment = params["frame"]["urlFragment"].as_str();
                    self.worker.url = [url, fragment.unwrap_or_default()].concat();
                    self.committed = true;
                }
            }
            "Page.navigatedWithinDocument" if in_main_frame => {
                if let Some(url) = params["url"].as_str() {
                    url.clone_into(&mut self.worker.url);
                }
                self.committed = true;
            }
            "Page.loadEventFired" => self.finish_load(),
            "Page.frameStoppedLoading" if in_main_frame => self.finish_load(),
            "Page.javascriptDialogOpening" => {
                self.page_send("Page.handleJavaScriptDialog", json!({ "accept": false }));
            }
            "Inspector.targetCrashed" => return Err(lost("the page renderer crashed")),
            "Inspector.detached" => return Err(lost("DevTools detached from the page")),
            _ => {}
        }
        Ok(())
    }

    fn observe_navigation(&mut self, reply: &Value) {
        if let Some(reason) = reply["error"]["message"].as_str() {
            return self.fail_load(reason);
        }
        let result = &reply["result"];
        if !(reply["error"].is_null() && result.is_object()) {
            return self.fail_load("DevTools rejected the navigation");
        }
        match result["errorText"].as_str().filter(|text| !text.is_empty()) {
            Some(reason) => self.fail_load(reason),
            None if result["loaderId"].is_null() => {
                self.committed = true;
                self.finish_load();
            }
            None => {}
        }
    }

    fn present(&mut self) {
        let frames_per_second = self.worker.spec.frames_per_second;
        let period = Duration::from_secs(1) / frames_per_second;
        let now = Instant::now();
        if now + period / 8 < self.next_frame_due || (self.received.is_none() && !self.unpublished)
        {
            return;
        }
        if let Some(frame) = self.received.take() {
            self.acknowledge_consumed();
            let decoded = self.decoder.decode_frame(frame.base64());
            self.unpublished = decoded || (self.unpublished && self.decoder.has_frame());
        }
        if self.unpublished && self.publish() {
            self.unpublished = false;
        }
        self.next_frame_due = self.next_frame_due.max(now - period) + period;
    }

    fn publish(&mut self) -> bool {
        let (decoder, encoding) = (&self.decoder, self.encoding);
        let width = self.worker.spec.width as usize;
        self.surfaces
            .publish(&self.worker.shared.frames, |target, stride| {
                decoder.compose_bgra(encoding, width, target, stride);
            })
    }
}
