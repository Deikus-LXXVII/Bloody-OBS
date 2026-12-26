use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{json, Value};
use std::borrow::Cow;
use std::ops::Range;
use std::time::{Duration, Instant};

pub const START_SCREENCAST: &str = "Page.startScreencast";
pub const STOP_SCREENCAST: &str = "Page.stopScreencast";
pub const ACKNOWLEDGE_FRAME: &str = "Page.screencastFrameAck";
pub const DETACHED: &str = "Target.detachedFromTarget";

const SCREENCAST_FRAME: &str = "Page.screencastFrame";
const CALL_TIMEOUT: Duration = Duration::from_secs(10);

pub enum End {
    Closed,
    Lost(String),
}

pub fn lost(reason: impl std::fmt::Display) -> End {
    End::Lost(reason.to_string())
}

pub struct ScreencastFrame {
    pub sequence: i64,
    payload: Vec<u8>,
    data: Range<usize>,
}

impl ScreencastFrame {
    pub fn base64(&self) -> &[u8] {
        &self.payload[self.data.clone()]
    }

    pub fn acknowledgement(sequence: i64) -> Value {
        json!({ "sessionId": sequence })
    }
}

pub enum Message {
    Reply { id: u64, body: Value },
    Frame(ScreencastFrame),
    Event { method: String, params: Value },
}

pub struct Addressed {
    pub session: Option<String>,
    pub message: Message,
}

#[derive(Deserialize)]
struct Envelope<'payload> {
    id: Option<u64>,
    method: Option<String>,
    #[serde(rename = "sessionId")]
    session: Option<String>,
    #[serde(borrow)]
    params: Option<&'payload RawValue>,
}

#[derive(Deserialize)]
struct FrameParams<'payload> {
    #[serde(borrow)]
    data: Cow<'payload, str>,
    #[serde(rename = "sessionId")]
    sequence: i64,
}

enum FrameData {
    InPlace(Range<usize>),
    Unescaped(String),
}

pub fn parse(payload: Vec<u8>) -> Option<Addressed> {
    let envelope: Envelope = serde_json::from_slice(&payload).ok()?;
    let session = envelope.session;
    if let Some(id) = envelope.id {
        let body = serde_json::from_slice(&payload).ok()?;
        return Some(Addressed {
            session,
            message: Message::Reply { id, body },
        });
    }
    let method = envelope.method?;
    let params = envelope.params.map_or("null", RawValue::get);
    if method != SCREENCAST_FRAME {
        let params = serde_json::from_str(params).ok()?;
        return Some(Addressed {
            session,
            message: Message::Event { method, params },
        });
    }
    let FrameParams { data, sequence } = serde_json::from_str(params).ok()?;
    let data = match data {
        Cow::Borrowed(text) => {
            let start = text.as_ptr() as usize - payload.as_ptr() as usize;
            FrameData::InPlace(start..start + text.len())
        }
        Cow::Owned(text) => FrameData::Unescaped(text),
    };
    let (payload, data) = match data {
        FrameData::InPlace(range) => (payload, range),
        FrameData::Unescaped(text) => {
            let range = 0..text.len();
            (text.into_bytes(), range)
        }
    };
    Some(Addressed {
        session,
        message: Message::Frame(ScreencastFrame {
            sequence,
            payload,
            data,
        }),
    })
}

fn call_result(method: &str, mut body: Value) -> Result<Value, String> {
    if let Some(reason) = body["error"]["message"].as_str() {
        return Err(format!("{method} failed: {reason}"));
    }
    if !body["error"].is_null() {
        return Err(format!("{method} failed: {}", body["error"]));
    }
    if !body["result"].is_object() {
        return Err(format!("{method} returned an invalid result"));
    }
    Ok(body["result"].take())
}

fn text_field(result: &Value, field: &str) -> Result<String, End> {
    result[field]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| lost(format!("DevTools did not return a {field}")))
}

pub trait Client {
    fn send(&mut self, session: Option<&str>, method: &str, params: Value) -> u64;

    fn await_reply(&mut self, id: u64, deadline: Instant) -> Result<Option<Value>, End>;

    fn try_call(
        &mut self,
        session: Option<&str>,
        method: &str,
        params: Value,
    ) -> Result<Result<Value, String>, End> {
        let id = self.send(session, method, params);
        let body = self
            .await_reply(id, Instant::now() + CALL_TIMEOUT)?
            .ok_or_else(|| lost(format!("{method} timed out")))?;
        Ok(call_result(method, body))
    }

    fn call(&mut self, session: Option<&str>, method: &str, params: Value) -> Result<Value, End> {
        self.try_call(session, method, params)?.map_err(lost)
    }

    fn create_context(&mut self) -> Result<String, End> {
        let params = json!({ "disposeOnDetach": true });
        let created = self.call(None, CREATE_CONTEXT, params)?;
        text_field(&created, "browserContextId")
    }

    fn create_target(&mut self, context: Option<&str>) -> Result<String, End> {
        let mut params = json!({ "url": "about:blank", "newWindow": true });
        if let Some(context) = context {
            params["browserContextId"] = json!(context);
        }
        let created = self.call(None, "Target.createTarget", params)?;
        text_field(&created, "targetId")
    }

    fn attach(&mut self, target: &str) -> Result<String, End> {
        let params = json!({ "targetId": target, "flatten": true });
        let attached = self.call(None, "Target.attachToTarget", params)?;
        text_field(&attached, "sessionId")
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
}

pub const CREATE_CONTEXT: &str = "Target.createBrowserContext";
pub const DISPOSE_CONTEXT: &str = "Target.disposeBrowserContext";

pub fn created_context(reply: &Value) -> Option<String> {
    reply["result"]["browserContextId"]
        .as_str()
        .map(str::to_owned)
}
