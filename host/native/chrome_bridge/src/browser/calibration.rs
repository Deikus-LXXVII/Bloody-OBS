use super::{Signal, Supervisor, SUPERVISOR};
use crate::cdp::{Client, End, Message, ScreencastFrame};
use crate::cdp::{ACKNOWLEDGE_FRAME, START_SCREENCAST, STOP_SCREENCAST};
use crate::image::{AlphaEncoding, FrameDecoder};
use serde_json::json;
use std::ops::RangeInclusive;
use std::time::{Duration, Instant};

const TIMEOUT: Duration = Duration::from_secs(5);
const SIDE: u32 = 16;
const EXPECTED_ALPHA: RangeInclusive<u8> = 112..=144;
const STRAIGHT_RED: u8 = 192;
const PAGE: &str = "data:text/html,<body style='margin:0'><div style='position:fixed;inset:0;background:rgba(255,255,255,0.5)'></div>";

fn encoding_of(decoder: &FrameDecoder) -> Option<AlphaEncoding> {
    let (red, alpha) = decoder.first_red_and_alpha()?;
    EXPECTED_ALPHA
        .contains(&alpha)
        .then_some(if red > STRAIGHT_RED {
            AlphaEncoding::Straight
        } else {
            AlphaEncoding::Premultiplied
        })
}

impl Supervisor {
    pub(super) fn calibrate(&mut self) -> Result<(AlphaEncoding, String), End> {
        let targets = self.call(None, "Target.getTargets", json!({}))?;
        let initial = targets["targetInfos"]
            .as_array()
            .and_then(|infos| infos.iter().find(|info| info["type"] == "page"))
            .and_then(|info| info["targetId"].as_str())
            .map(str::to_owned);
        let target = match initial {
            Some(target) => target,
            None => self.create_target(None)?,
        };
        let session = self.attach(&target)?;
        self.browser
            .routes()
            .sessions
            .insert(session.clone(), SUPERVISOR);
        let encoding = self.sample_encoding(&session)?;
        self.browser.routes().sessions.remove(&session);
        Ok((encoding, target))
    }

    fn sample_encoding(&mut self, session: &str) -> Result<AlphaEncoding, End> {
        self.set_viewport(session, SIDE, SIDE)?;
        self.call(Some(session), START_SCREENCAST, json!({ "format": "png" }))?;
        self.send(Some(session), "Page.navigate", json!({ "url": PAGE }));
        let deadline = Instant::now() + TIMEOUT;
        let mut decoder = FrameDecoder::default();
        let encoding = loop {
            let signal = if Instant::now() < deadline {
                self.receive(Some(deadline))?
            } else {
                None
            };
            let Some(signal) = signal else {
                eprintln!("bloody_chrome_bridge: alpha calibration timed out");
                break AlphaEncoding::Premultiplied;
            };
            let Signal::Message(Message::Frame(frame)) = signal else {
                continue;
            };
            let acknowledgement = ScreencastFrame::acknowledgement(frame.sequence);
            self.send(Some(session), ACKNOWLEDGE_FRAME, acknowledgement);
            if !decoder.decode_frame(frame.base64()) {
                continue;
            }
            if let Some(encoding) = encoding_of(&decoder) {
                break encoding;
            }
        };
        self.call(Some(session), STOP_SCREENCAST, json!({}))?;
        Ok(encoding)
    }
}
