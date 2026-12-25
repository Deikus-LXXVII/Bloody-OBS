use super::{lost, End, Request, Signal, Worker};
use crate::abi;
use crate::image::{self, AlphaEncoding, Rgba};
use crate::input::{self, HeldButtons};
use crate::scripts;
use crate::surface::SurfaceRing;
use crate::websocket::MessageWriter;
use serde_json::{json, Value};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const CALL_TIMEOUT: Duration = Duration::from_secs(10);
const CALIBRATION_TIMEOUT: Duration = Duration::from_secs(5);
const IDLE_WAIT: Duration = Duration::from_secs(3600);
const CALIBRATION_SIDE: u32 = 16;
const CALIBRATION_ALPHA: std::ops::RangeInclusive<u8> = 112..=144;
const CALIBRATION_STRAIGHT_RED: u8 = 192;
const CALIBRATION_PAGE: &str = "data:text/html,<body style='margin:0'><div style='position:fixed;inset:0;background:rgba(255,255,255,0.5)'></div>";

fn frame_image(params: &Value) -> Option<Rgba> {
    image::decode_base64(params["data"].as_str()?).and_then(|bytes| image::decode_png(&bytes))
}

pub(super) struct Session<'worker> {
    worker: &'worker mut Worker,
    writer: MessageWriter,
    pump: Option<JoinHandle<()>>,
    next_id: u64,
    page: String,
    main_frame: String,
    encoding: AlphaEncoding,
    css_script: Option<String>,
    navigation: Option<u64>,
    loading: bool,
    committed: bool,
    held: HeldButtons,
    received: Option<Value>,
    pixels: Vec<u8>,
    unpublished: bool,
    surfaces: SurfaceRing,
    next_frame_due: Instant,
}

impl<'worker> Session<'worker> {
    pub(super) fn start(worker: &'worker mut Worker) -> Result<Self, End> {
        let (writer, pump) = worker.connect()?;
        let surfaces = SurfaceRing::new(worker.spec.width, worker.spec.height);
        let mut session = Self {
            worker,
            writer,
            pump: Some(pump),
            next_id: 0,
            page: String::new(),
            main_frame: String::new(),
            encoding: AlphaEncoding::Premultiplied,
            css_script: None,
            navigation: None,
            loading: true,
            committed: false,
            held: HeldButtons::default(),
            received: None,
            pixels: Vec::new(),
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
        let wake = if frame_waiting {
            self.next_frame_due
        } else {
            Instant::now() + IDLE_WAIT
        };
        let mut signal = self.next(wake)?;
        while let Some(current) = signal {
            self.handle(current)?;
            signal = self.next(Instant::now())?;
        }
        self.present();
        Ok(())
    }

    fn next(&mut self, deadline: Instant) -> Result<Option<Signal>, End> {
        match self.worker.backlog.pop_front() {
            Some(signal) => Ok(Some(signal)),
            None => self.worker.receive(deadline),
        }
    }

    fn handle(&mut self, signal: Signal) -> Result<(), End> {
        match signal {
            Signal::Request(request) => self.apply(request),
            Signal::Protocol(generation, message) if generation == self.worker.generation => {
                self.observe(message)
            }
            Signal::Ping(generation, payload) if generation == self.worker.generation => {
                self.writer.send_pong(&payload).map_err(lost)
            }
            Signal::Protocol(..)
            | Signal::Ping(..)
            | Signal::Disconnected(_)
            | Signal::Endpoint(..) => Ok(()),
        }
    }

    fn send(&mut self, session: Option<&str>, method: &str, params: Value) -> Result<u64, End> {
        self.next_id += 1;
        let mut message = json!({ "id": self.next_id, "method": method, "params": params });
        if let Some(session) = session {
            message["sessionId"] = json!(session);
        }
        self.writer
            .send_text(&message.to_string())
            .map_err(|error| lost(format!("could not send {method}: {error}")))?;
        Ok(self.next_id)
    }

    fn call(&mut self, session: Option<&str>, method: &str, params: Value) -> Result<Value, End> {
        let id = self.send(session, method, params)?;
        let deadline = Instant::now() + CALL_TIMEOUT;
        loop {
            match self.worker.receive(deadline)? {
                Some(Signal::Protocol(generation, mut message))
                    if generation == self.worker.generation && message["id"] == id =>
                {
                    return match message["error"]["message"].as_str() {
                        Some(reason) => Err(lost(format!("{method} failed: {reason}"))),
                        None => Ok(message["result"].take()),
                    };
                }
                Some(signal) => self.worker.backlog.push_back(signal),
                None => return Err(lost(format!("{method} timed out"))),
            }
        }
    }

    fn page_send(&mut self, method: &str, params: Value) -> Result<u64, End> {
        let page = self.page.clone();
        self.send(Some(&page), method, params)
    }

    fn page_call(&mut self, method: &str, params: Value) -> Result<Value, End> {
        let page = self.page.clone();
        self.call(Some(&page), method, params)
    }

    fn evaluate(&mut self, script: &str) -> Result<(), End> {
        let params = json!({ "expression": script, "userGesture": true });
        self.page_send("Runtime.evaluate", params).map(drop)
    }

    fn attach(&mut self, target: &str) -> Result<String, End> {
        let params = json!({ "targetId": target, "flatten": true });
        let attached = self.call(None, "Target.attachToTarget", params)?;
        attached["sessionId"]
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| lost("DevTools did not return a session"))
    }

    fn create_target(&mut self) -> Result<String, End> {
        let params = json!({ "url": "about:blank", "newWindow": true });
        let created = self.call(None, "Target.createTarget", params)?;
        created["targetId"]
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| lost("DevTools did not return a target"))
    }

    fn set_viewport(&mut self, session: &str, width: u32, height: u32) -> Result<(), End> {
        self.call(Some(session), "Page.enable", json!({}))?;
        let metrics =
            json!({ "width": width, "height": height, "deviceScaleFactor": 1, "mobile": false });
        self.call(Some(session), "Emulation.setDeviceMetricsOverride", metrics)?;
        let clear = json!({ "color": { "r": 0, "g": 0, "b": 0, "a": 0 } });
        self.call(
            Some(session),
            "Emulation.setDefaultBackgroundColorOverride",
            clear,
        )?;
        Ok(())
    }

    fn calibrate(&mut self, session: &str) -> Result<AlphaEncoding, End> {
        self.set_viewport(session, CALIBRATION_SIDE, CALIBRATION_SIDE)?;
        self.call(
            Some(session),
            "Page.startScreencast",
            json!({ "format": "png" }),
        )?;
        self.send(
            Some(session),
            "Page.navigate",
            json!({ "url": CALIBRATION_PAGE }),
        )?;
        let deadline = Instant::now() + CALIBRATION_TIMEOUT;
        let encoding = loop {
            let Some(signal) = self.worker.receive(deadline)? else {
                eprintln!("bloody_chrome_bridge: alpha calibration timed out");
                break AlphaEncoding::Premultiplied;
            };
            let message = match signal {
                Signal::Protocol(generation, message) if generation == self.worker.generation => {
                    message
                }
                other => {
                    self.worker.backlog.push_back(other);
                    continue;
                }
            };
            if message["method"] != "Page.screencastFrame" {
                continue;
            }
            let ack = json!({ "sessionId": message["params"]["sessionId"] });
            self.send(Some(session), "Page.screencastFrameAck", ack)?;
            let sample = frame_image(&message["params"])
                .and_then(|image| Some((*image.pixels.first()?, *image.pixels.get(3)?)));
            match sample {
                Some((red, alpha)) if CALIBRATION_ALPHA.contains(&alpha) => {
                    break if red > CALIBRATION_STRAIGHT_RED {
                        AlphaEncoding::Straight
                    } else {
                        AlphaEncoding::Premultiplied
                    };
                }
                _ => {}
            }
        };
        self.call(Some(session), "Page.stopScreencast", json!({}))?;
        Ok(encoding)
    }

    fn prepare(&mut self) -> Result<(), End> {
        let targets = self.call(None, "Target.getTargets", json!({}))?;
        let initial = targets["targetInfos"]
            .as_array()
            .and_then(|infos| infos.iter().find(|info| info["type"] == "page"))
            .and_then(|info| info["targetId"].as_str())
            .map(str::to_owned);
        let calibration_target = match initial {
            Some(target) => target,
            None => self.create_target()?,
        };
        let calibration = self.attach(&calibration_target)?;
        self.encoding = self.calibrate(&calibration)?;
        self.main_frame = self.create_target()?;
        self.page = self.attach(&self.main_frame.clone())?;
        self.call(
            None,
            "Target.closeTarget",
            json!({ "targetId": calibration_target }),
        )?;
        let page = self.page.clone();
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
        self.worker
            .backlog
            .retain(|signal| matches!(signal, Signal::Request(_)));
        if !self.worker.suspended {
            self.start_screencast()?;
        }
        self.navigate()
    }

    fn start_screencast(&mut self) -> Result<(), End> {
        let params = json!({
            "format": "png",
            "maxWidth": self.worker.spec.width,
            "maxHeight": self.worker.spec.height,
            "everyNthFrame": 1,
        });
        self.page_send("Page.startScreencast", params).map(drop)
    }

    fn navigate(&mut self) -> Result<(), End> {
        self.committed = false;
        let params = json!({ "url": self.worker.url });
        self.navigation = Some(self.page_send("Page.navigate", params)?);
        Ok(())
    }

    fn install_css(&mut self) -> Result<(), End> {
        if let Some(identifier) = self.css_script.take() {
            self.page_call(
                "Page.removeScriptToEvaluateOnNewDocument",
                json!({ "identifier": identifier }),
            )?;
        }
        let script = scripts::custom_css(&self.worker.css);
        let added = self.page_call(
            "Page.addScriptToEvaluateOnNewDocument",
            json!({ "source": script }),
        )?;
        self.css_script = added["identifier"].as_str().map(str::to_owned);
        self.evaluate(&script)
    }

    fn begin_load(&mut self) {
        self.loading = true;
        self.committed = false;
        self.worker.report_address(abi::WEB_STATE_LOADING);
    }

    fn finish_load(&mut self) -> Result<(), End> {
        if !(self.loading && self.committed) {
            return Ok(());
        }
        self.loading = false;
        self.worker.report_address(abi::WEB_STATE_READY);
        if self.worker.muted {
            self.evaluate(&scripts::mute(true))?;
        }
        Ok(())
    }

    fn fail_load(&mut self, reason: &str) {
        if !self.loading {
            return;
        }
        self.loading = false;
        self.worker
            .report(abi::WEB_STATE_FAILED, reason.as_bytes().to_vec());
    }

    fn set_suspended(&mut self, suspended: bool) -> Result<(), End> {
        if suspended == self.worker.suspended {
            return Ok(());
        }
        self.worker.suspended = suspended;
        self.evaluate(&scripts::visibility(!suspended))?;
        if suspended {
            self.page_send("Page.stopScreencast", json!({}))?;
            self.received = None;
            self.unpublished = false;
            self.worker.shared.frames.take();
            self.worker.report_address(abi::WEB_STATE_SUSPENDED);
        } else {
            self.start_screencast()?;
            self.worker.report_address(abi::WEB_STATE_READY);
        }
        Ok(())
    }

    fn apply(&mut self, request: Request) -> Result<(), End> {
        match request {
            Request::Reload => {
                self.begin_load();
                self.navigation = None;
                self.page_send("Page.reload", json!({})).map(drop)
            }
            Request::Navigate(url) => {
                self.worker.url = url;
                self.begin_load();
                self.navigate()
            }
            Request::SetCss(css) => {
                self.worker.css = css;
                self.install_css()
            }
            Request::EvaluateScript(script) => self.evaluate(&script),
            Request::SetMuted(muted) => {
                self.worker.muted = muted;
                self.evaluate(&scripts::mute(muted))
            }
            Request::SetSuspended(suspended) => self.set_suspended(suspended),
            Request::ProbeAlpha => {
                if !self.pixels.is_empty() {
                    let counts = image::alpha_counts(&self.pixels);
                    self.worker.report(abi::WEB_STATE_ALPHA, counts);
                }
                Ok(())
            }
            Request::Input(kind, event) => match input::translate(kind, &event, &mut self.held) {
                Some((method, params)) => self.page_send(method, params).map(drop),
                None => Ok(()),
            },
            Request::Close => Err(End::Closed),
        }
    }

    fn observe(&mut self, mut message: Value) -> Result<(), End> {
        if let Some(id) = message["id"].as_u64() {
            if self.navigation == Some(id) {
                self.navigation = None;
                return self.observe_navigation(&message["result"]);
            }
            return Ok(());
        }
        let method = message["method"].as_str().unwrap_or_default().to_owned();
        if method == "Target.detachedFromTarget" && message["params"]["sessionId"] == self.page {
            return Err(lost("the page was closed"));
        }
        if message["sessionId"] != self.page {
            return Ok(());
        }
        let params = message["params"].take();
        let in_main_frame = params["frameId"] == self.main_frame;
        match method.as_str() {
            "Page.screencastFrame" => {
                let ack = json!({ "sessionId": params["sessionId"] });
                self.page_send("Page.screencastFrameAck", ack)?;
                if !self.worker.suspended {
                    self.received = Some(params);
                }
            }
            "Page.frameStartedLoading" if in_main_frame && !self.loading => self.begin_load(),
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
            "Page.loadEventFired" => self.finish_load()?,
            "Page.frameStoppedLoading" if in_main_frame => self.finish_load()?,
            "Page.javascriptDialogOpening" => {
                self.page_send("Page.handleJavaScriptDialog", json!({ "accept": false }))?;
            }
            "Inspector.targetCrashed" => return Err(lost("the page renderer crashed")),
            "Inspector.detached" => return Err(lost("DevTools detached from the page")),
            _ => {}
        }
        Ok(())
    }

    fn observe_navigation(&mut self, result: &Value) -> Result<(), End> {
        match result["errorText"].as_str().filter(|text| !text.is_empty()) {
            Some(reason) => self.fail_load(reason),
            None if result["loaderId"].is_null() => {
                self.committed = true;
                self.finish_load()?;
            }
            None => {}
        }
        Ok(())
    }

    fn present(&mut self) {
        let frames_per_second = self.worker.spec.frames_per_second;
        let period = Duration::from_secs(1) / frames_per_second;
        let now = Instant::now();
        if now + period / 8 < self.next_frame_due || (self.received.is_none() && !self.unpublished)
        {
            return;
        }
        if let Some(image) = self.received.take().as_ref().and_then(frame_image) {
            image::compose_bgra(
                &image,
                self.encoding,
                self.worker.spec.width as usize,
                self.worker.spec.height as usize,
                &mut self.pixels,
            );
            self.unpublished = true;
        }
        if self.unpublished
            && self
                .surfaces
                .publish(&self.pixels, &self.worker.shared.frames)
        {
            self.unpublished = false;
        }
        self.next_frame_due = self.next_frame_due.max(now - period) + period;
    }
}

impl Drop for Session<'_> {
    fn drop(&mut self) {
        self.writer.disconnect();
        if let Some(pump) = self.pump.take() {
            if pump.join().is_err() {
                eprintln!("bloody_chrome_bridge: the DevTools reader panicked");
            }
        }
    }
}
