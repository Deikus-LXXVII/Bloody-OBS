use crate::abi::{self, BhInput};
use serde_json::{json, Value};

const MODIFIER_PAIRS: [(u32, u32); 4] = [(1, 8), (2, 2), (4, 1), (8, 4)];
const SHIFT: u32 = 1;
const VIRTUAL_ENTER: u32 = 13;
const MOUSE_EVENT: &str = "Input.dispatchMouseEvent";
const KEY_EVENT: &str = "Input.dispatchKeyEvent";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum InputKind {
    PointerMove,
    PointerDown,
    PointerUp,
    Wheel,
    KeyDown,
    KeyUp,
    Text,
}

impl InputKind {
    pub fn parse(event: &BhInput) -> Option<Self> {
        match event.kind {
            abi::WEB_INPUT_MOVE => Some(Self::PointerMove),
            abi::WEB_INPUT_DOWN => Some(Self::PointerDown),
            abi::WEB_INPUT_UP => Some(Self::PointerUp),
            abi::WEB_INPUT_WHEEL => Some(Self::Wheel),
            abi::WEB_INPUT_KEY_DOWN => Some(Self::KeyDown),
            abi::WEB_INPUT_KEY_UP => Some(Self::KeyUp),
            abi::WEB_INPUT_CHAR => Some(Self::Text),
            _ => None,
        }
    }
}

#[derive(Default)]
pub struct HeldButtons(u32);

#[derive(Clone, Copy)]
struct Button {
    name: &'static str,
    bit: u32,
}

const BUTTONS: [Button; 3] = [
    Button {
        name: "left",
        bit: 1,
    },
    Button {
        name: "middle",
        bit: 4,
    },
    Button {
        name: "right",
        bit: 2,
    },
];

fn finite(value: f32) -> f64 {
    if value.is_finite() {
        f64::from(value)
    } else {
        0.0
    }
}

fn protocol_modifiers(mask: u32) -> u32 {
    MODIFIER_PAIRS
        .into_iter()
        .filter(|(host, _)| mask & host != 0)
        .fold(0, |held, (_, protocol)| held | protocol)
}

fn key_name(virtual_key: u32, shifted: bool) -> String {
    let named = match virtual_key {
        8 => "Backspace",
        9 => "Tab",
        VIRTUAL_ENTER => "Enter",
        16 => "Shift",
        17 => "Control",
        18 => "Alt",
        27 => "Escape",
        32 => " ",
        33 => "PageUp",
        34 => "PageDown",
        35 => "End",
        36 => "Home",
        37 => "ArrowLeft",
        38 => "ArrowUp",
        39 => "ArrowRight",
        40 => "ArrowDown",
        45 => "Insert",
        46 => "Delete",
        91 => "Meta",
        48..=57 => return char::from(virtual_key as u8).to_string(),
        65..=90 => {
            let letter = char::from(virtual_key as u8);
            return if shifted {
                letter.to_string()
            } else {
                letter.to_ascii_lowercase().to_string()
            };
        }
        112..=123 => return format!("F{}", virtual_key - 111),
        _ => "Unidentified",
    };
    named.to_owned()
}

fn key_event(kind: &str, event: &BhInput) -> Value {
    json!({
        "type": kind,
        "modifiers": protocol_modifiers(event.mods),
        "windowsVirtualKeyCode": event.key,
        "nativeVirtualKeyCode": event.key,
        "key": key_name(event.key, event.mods & SHIFT != 0),
    })
}

pub fn translate(
    kind: InputKind,
    event: &BhInput,
    held: &mut HeldButtons,
) -> Option<(&'static str, Value)> {
    let mouse = |kind: &str, button: &str, buttons: u32| {
        json!({
            "type": kind,
            "x": finite(event.x),
            "y": finite(event.y),
            "modifiers": protocol_modifiers(event.mods),
            "button": button,
            "buttons": buttons,
        })
    };
    let pressed_button = || BUTTONS.get(event.key as usize).copied();
    let translated = match kind {
        InputKind::PointerMove => {
            let dragging = BUTTONS
                .iter()
                .find(|button| held.0 & button.bit != 0)
                .map_or("none", |button| button.name);
            (MOUSE_EVENT, mouse("mouseMoved", dragging, held.0))
        }
        InputKind::PointerDown | InputKind::PointerUp => {
            let button = pressed_button()?;
            let kind = if kind == InputKind::PointerDown {
                held.0 |= button.bit;
                "mousePressed"
            } else {
                held.0 &= !button.bit;
                "mouseReleased"
            };
            let mut params = mouse(kind, button.name, held.0);
            params["clickCount"] = json!(1);
            (MOUSE_EVENT, params)
        }
        InputKind::Wheel => {
            let mut params = mouse("mouseWheel", "none", held.0);
            params["deltaX"] = json!(finite(event.dx));
            params["deltaY"] = json!(finite(event.dy));
            (MOUSE_EVENT, params)
        }
        InputKind::KeyDown if event.key == VIRTUAL_ENTER => {
            let mut params = key_event("keyDown", event);
            params["text"] = json!("\r");
            (KEY_EVENT, params)
        }
        InputKind::KeyDown => (KEY_EVENT, key_event("rawKeyDown", event)),
        InputKind::KeyUp => (KEY_EVENT, key_event("keyUp", event)),
        InputKind::Text => {
            let character =
                char::from_u32(event.text_utf32).filter(|character| !character.is_control())?;
            (
                KEY_EVENT,
                json!({
                    "type": "char",
                    "modifiers": protocol_modifiers(event.mods),
                    "text": character.to_string(),
                }),
            )
        }
    };
    Some(translated)
}
