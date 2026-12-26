use crate::abi::*;
use crate::cdp::{self, Message};
use crate::image::{decode_base64, AlphaEncoding, FrameDecoder};
use crate::input::{translate, HeldButtons, InputKind};
use crate::view::Request;
use crate::websocket::{client_frame, Endpoint, Incoming, MessageReader};
use serde_json::json;

fn event(kind: u32, mods: u32, key: u32, text: u32) -> BhInput {
    BhInput {
        kind,
        mods,
        x: 12.0,
        y: f32::NAN,
        dx: 0.0,
        dy: 120.0,
        key,
        text_utf32: text,
    }
}

#[test]
fn devtools_endpoint_is_parsed_only_for_loopback_announcements() {
    assert_eq!(
        Endpoint::parse("DevTools listening on ws://127.0.0.1:5123/devtools/browser/ab-cd\r"),
        Some(Endpoint {
            port: 5123,
            path: "/devtools/browser/ab-cd".to_owned()
        })
    );
    assert_eq!(
        Endpoint::parse("DevTools listening on ws://10.0.0.1:1/x"),
        None
    );
    assert_eq!(Endpoint::parse("[0101] ERROR something else"), None);
}

#[test]
fn server_frames_are_reassembled_around_interleaved_pings() {
    let long = vec![b'z'; 300];
    let mut stream = vec![0x01, 3, b'a', b'b', b'c', 0x89, 1, b'!', 0x80, 126, 1, 44];
    stream.extend(&long);
    stream.extend([0x88, 0]);
    let mut reader = MessageReader::new(stream.as_slice());
    assert_eq!(
        reader.next_message().expect("ping"),
        Incoming::Ping(b"!".to_vec())
    );
    let mut expected = b"abc".to_vec();
    expected.extend(long);
    assert_eq!(
        reader.next_message().expect("text"),
        Incoming::Text(expected)
    );
    assert_eq!(reader.next_message().expect("close"), Incoming::Closed);
    assert!(reader.next_message().is_err());
    assert!(MessageReader::new([0x81, 0x81, 0, 0, 0, 0, 1].as_slice())
        .next_message()
        .is_err());
    assert!(MessageReader::new([0x81, 5, b'a'].as_slice())
        .next_message()
        .is_err());
}

#[test]
fn framing_violations_are_rejected() {
    let mut oversized_ping = vec![0x89, 126, 0, 126];
    oversized_ping.extend([0; 126]);
    for (violation, stream, expected_reason) in [
        ("orphan continuation", vec![0x80, 1, b'a'], "continuation"),
        (
            "text inside a fragmented message",
            vec![0x01, 1, b'a', 0x81, 1, b'b'],
            "fragmented",
        ),
        (
            "binary inside a fragmented message",
            vec![0x01, 1, b'a', 0x82, 1, b'b'],
            "fragmented",
        ),
        ("fragmented ping", vec![0x09, 0], "control"),
        ("fragmented close", vec![0x08, 0], "control"),
        ("oversized ping", oversized_ping, "control"),
        (
            "oversized reserved opcode",
            vec![0x8B, 127, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00],
            "unknown opcode",
        ),
        (
            "reserved opcode without payload",
            vec![0x8B, 126, 0x04, 0x00],
            "unknown opcode",
        ),
        ("rsv1 bit set", vec![0xC1, 1, b'a'], "reserved"),
        ("rsv2 bit set", vec![0xA1, 1, b'a'], "reserved"),
        ("rsv3 bit set", vec![0x91, 1, b'a'], "reserved"),
    ] {
        let error = MessageReader::new(stream.as_slice())
            .next_message()
            .expect_err(violation);
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData, "{violation}");
        assert!(
            error.to_string().contains(expected_reason),
            "{violation}: {error}"
        );
    }
    assert_eq!(
        MessageReader::new([0x01, 0, 0x80, 1, b'a'].as_slice())
            .next_message()
            .expect("an empty first fragment is valid"),
        Incoming::Text(b"a".to_vec())
    );
}

#[test]
fn devtools_paths_and_ports_are_strictly_validated() {
    for path in [
        "a b", "a\tb", "a\rb", "a\nb", "a\0b", "a\u{1}b", "a\u{7f}b", "a\u{80}b", "café",
    ] {
        let line = format!("DevTools listening on ws://127.0.0.1:1/{path}");
        assert_eq!(Endpoint::parse(&line), None, "{path:?}");
    }
    for port in ["", "0", "+9222", "65536", "92a2"] {
        let line = format!("DevTools listening on ws://127.0.0.1:{port}/devtools/browser/id");
        assert_eq!(Endpoint::parse(&line), None, "{port:?}");
    }
}

#[cfg(unix)]
#[test]
fn discovery_skips_files_that_cannot_be_executed() {
    use std::os::unix::fs::PermissionsExt;

    let file = |name: &str, mode: u32| {
        let path = std::env::temp_dir().join(format!("bobs-{name}-{}", std::process::id()));
        std::fs::write(&path, "").expect("file");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).expect("mode");
        path
    };
    let plain = file("plain-candidate", 0o600);
    let other_only = file("other-only-candidate", 0o001);
    let runnable = file("runnable-candidate", 0o700);
    assert_eq!(
        crate::discovery::first_launchable([plain.clone(), other_only.clone(), runnable.clone(),]),
        Some(runnable.clone())
    );
    assert_eq!(
        crate::discovery::first_launchable([plain.clone(), other_only.clone()]),
        None
    );
    for path in [plain, other_only, runnable] {
        std::fs::remove_file(path).expect("cleanup");
    }
}

#[test]
fn client_frames_are_masked_with_the_right_length_encoding() {
    let mask = [1, 2, 3, 4];
    for length in [0usize, 125, 126, 65_535, 65_536] {
        let payload: Vec<u8> = (0..length).map(|index| index as u8).collect();
        let frame = client_frame(1, &payload, mask);
        assert_eq!(frame[0], 0x81);
        assert_eq!(frame[1] & 0x80, 0x80);
        let header = match length {
            0..=125 => 2,
            126..=65_535 => 4,
            _ => 10,
        };
        assert_eq!(frame.len(), header + 4 + length);
        let unmasked: Vec<u8> = frame[header + 4..]
            .iter()
            .zip(mask.iter().cycle())
            .map(|(byte, key)| byte ^ key)
            .collect();
        assert_eq!(unmasked, payload);
    }
}

#[test]
fn base64_decodes_every_padding_length() {
    for (encoded, decoded) in [
        ("", ""),
        ("Zg==", "f"),
        ("Zm8=", "fo"),
        ("Zm9v", "foo"),
        ("Zm9vYg==", "foob"),
        ("Zm9vYmE=", "fooba"),
        ("Zm9vYmFy", "foobar"),
    ] {
        assert_eq!(base64_bytes(encoded).as_deref(), Some(decoded.as_bytes()));
    }
    assert_eq!(base64_bytes("Z"), None);
    assert_eq!(base64_bytes("Zm9v!A=="), None);
}

fn base64_bytes(text: &str) -> Option<Vec<u8>> {
    let mut bytes = vec![0xAA; 9];
    decode_base64(text.as_bytes(), &mut bytes).then_some(bytes)
}

#[test]
fn base64_accepts_exactly_its_alphabet_in_every_position() {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for length in 2..=4 {
        for position in 0..length {
            for symbol in 0..=u8::MAX {
                let mut text = vec![b'A'; length];
                text[position] = symbol;
                if symbol == b'=' && position + 1 == length {
                    continue;
                }
                let expected = ALPHABET.iter().position(|entry| *entry == symbol);
                let mut bytes = Vec::new();
                assert_eq!(decode_base64(&text, &mut bytes), expected.is_some());
                if let Some(value) = expected {
                    let bits = (value as u32) << (6 * (3 - position) + 8);
                    assert_eq!(bytes, bits.to_be_bytes()[..length - 1]);
                }
            }
        }
    }
}

fn encoded_png(width: u32, color: png::ColorType, pixels: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, width, 1);
    encoder.set_color(color);
    encoder.set_depth(png::BitDepth::Eight);
    encoder
        .write_header()
        .and_then(|mut writer| writer.write_image_data(pixels))
        .expect("png");
    bytes
}

fn decoded(bytes: &[u8]) -> FrameDecoder {
    let mut decoder = FrameDecoder::default();
    assert!(decoder.decode_png(bytes));
    decoder
}

fn composed(
    decoder: &FrameDecoder,
    encoding: AlphaEncoding,
    width: usize,
    height: usize,
) -> Vec<u8> {
    let mut target = vec![0xAA; width * height * 4];
    decoder.compose_bgra(encoding, width, &mut target, width * 4);
    target
}

#[test]
fn png_pixels_become_premultiplied_bgra_for_both_source_encodings() {
    let bytes = encoded_png(2, png::ColorType::Rgba, &[200, 100, 50, 64, 9, 9, 9, 0]);
    let image = decoded(&bytes);
    assert_eq!(
        composed(&image, AlphaEncoding::Straight, 2, 1),
        [13, 25, 50, 64, 0, 0, 0, 0]
    );
    assert_eq!(
        composed(&image, AlphaEncoding::Premultiplied, 2, 1),
        [50, 64, 64, 64, 0, 0, 0, 0]
    );
    let opaque = decoded(&encoded_png(1, png::ColorType::Rgb, &[1, 2, 3]));
    assert_eq!(
        composed(&opaque, AlphaEncoding::Premultiplied, 2, 2),
        [3, 2, 1, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    );
    let gray = decoded(&encoded_png(1, png::ColorType::Grayscale, &[7]));
    assert_eq!(
        composed(&gray, AlphaEncoding::Straight, 1, 1),
        [7, 7, 7, 255]
    );
    let translucent = decoded(&encoded_png(1, png::ColorType::GrayscaleAlpha, &[255, 128]));
    assert_eq!(
        composed(&translucent, AlphaEncoding::Straight, 1, 1),
        [128; 4]
    );
    assert!(!FrameDecoder::default().decode_png(b"not a png"));
}

#[test]
fn composing_respects_the_row_stride_of_the_target() {
    let image = decoded(&encoded_png(1, png::ColorType::Rgb, &[1, 2, 3]));
    let mut target = [0xAA; 24];
    image.compose_bgra(AlphaEncoding::Premultiplied, 2, &mut target, 12);
    let mut expected = [0xAA; 24];
    expected[..8].copy_from_slice(&[3, 2, 1, 255, 0, 0, 0, 0]);
    expected[12..20].fill(0);
    assert_eq!(target, expected);
}

#[test]
fn a_reused_decoder_keeps_the_last_frame_when_the_next_is_not_an_image() {
    let mut decoder = decoded(&encoded_png(2, png::ColorType::Rgb, &[1, 2, 3, 4, 5, 6]));
    assert!(!decoder.decode_png(b"not a png"));
    assert!(!decoder.decode_frame(b"!!!!"));
    assert_eq!(
        composed(&decoder, AlphaEncoding::Premultiplied, 2, 1),
        [3, 2, 1, 255, 6, 5, 4, 255]
    );
    assert!(decoder.decode_png(&encoded_png(1, png::ColorType::Rgb, &[9, 8, 7])));
    assert_eq!(
        composed(&decoder, AlphaEncoding::Premultiplied, 2, 1),
        [7, 8, 9, 255, 0, 0, 0, 0]
    );
}

#[test]
fn png_checksums_are_not_verified() {
    let mut bytes = encoded_png(1, png::ColorType::Rgb, &[1, 2, 3]);
    let data = bytes
        .windows(4)
        .position(|window| window == b"IDAT")
        .expect("image data");
    let length = u32::from_be_bytes(bytes[data - 4..data].try_into().expect("length")) as usize;
    let checksums = data + 4 + length - 4..data + 4 + length + 4;
    for byte in &mut bytes[checksums] {
        *byte ^= 0xFF;
    }
    assert_eq!(
        composed(&decoded(&bytes), AlphaEncoding::Premultiplied, 1, 1),
        [3, 2, 1, 255]
    );
}

#[test]
fn alpha_counts_separate_transparent_from_translucent() {
    let pixels = [0, 0, 0, 0, 1, 1, 1, 128, 2, 2, 2, 255, 0, 0, 0, 0];
    let image = decoded(&encoded_png(4, png::ColorType::Rgba, &pixels));
    let counts = |transparent: u64, translucent: u64| {
        Some([transparent.to_ne_bytes(), translucent.to_ne_bytes()].concat())
    };
    assert_eq!(image.alpha_counts(4, 1), counts(2, 1));
    assert_eq!(image.alpha_counts(5, 2), counts(8, 1));
    assert_eq!(image.alpha_counts(3, 1), counts(1, 1));
    assert_eq!(FrameDecoder::default().alpha_counts(4, 1), None);
}

#[test]
fn screencast_frames_are_read_from_the_original_message() {
    let frame = |payload: &str| match cdp::parse(payload.as_bytes().to_vec()) {
        Some(cdp::Addressed {
            session,
            message: Message::Frame(frame),
        }) => (session, frame.sequence, frame.base64().to_vec()),
        _ => panic!("not a frame: {payload}"),
    };
    let expected = (Some("page".to_owned()), 7, b"ab/+".to_vec());
    let plain = r#"{"method":"Page.screencastFrame","params":{"data":"ab/+","metadata":{"timestamp":1.5},"sessionId":7},"sessionId":"page"}"#;
    assert_eq!(frame(plain), expected);
    assert_eq!(frame(&plain.replace("ab/+", r"ab\/+")), expected);
    let without_data = r#"{"method":"Page.screencastFrame","params":{"sessionId":7}}"#;
    assert!(cdp::parse(without_data.as_bytes().to_vec()).is_none());
    assert!(cdp::parse(b"not json".to_vec()).is_none());
}

#[test]
fn commands_reject_malformed_arguments() {
    for (op, argument) in [
        (99, &b""[..]),
        (WEB_CMD_NAVIGATE, b""),
        (WEB_CMD_SET_CSS, &[0xff]),
        (WEB_CMD_SET_MUTED, &[2]),
        (WEB_CMD_SET_SUSPENDED, b"yes"),
    ] {
        assert!(Request::parse(op, argument).is_none(), "op {op}");
    }
    assert!(matches!(
        Request::parse(WEB_CMD_SET_CSS, b""),
        Some(Request::SetCss(css)) if css.is_empty()
    ));
    assert!(matches!(
        Request::parse(WEB_CMD_SET_SUSPENDED, &[1]),
        Some(Request::SetSuspended(true))
    ));
}

#[test]
fn input_maps_host_modifiers_buttons_and_keys_to_devtools() {
    let mut held = HeldButtons::default();
    let mut send = |kind, mods, key, text| {
        let event = event(kind, mods, key, text);
        translate(InputKind::parse(&event).expect("kind"), &event, &mut held)
    };
    let (method, down) = send(WEB_INPUT_DOWN, 1 | 8, 2, 0).expect("down");
    assert_eq!(method, "Input.dispatchMouseEvent");
    assert_eq!(
        down,
        json!({"type": "mousePressed", "x": 12.0, "y": 0.0, "modifiers": 12, "button": "right", "buttons": 2, "clickCount": 1})
    );
    let (_, drag) = send(WEB_INPUT_MOVE, 0, 0, 0).expect("drag");
    assert_eq!(
        (&drag["button"], &drag["buttons"]),
        (&json!("right"), &json!(2))
    );
    send(WEB_INPUT_UP, 0, 2, 0).expect("up");
    let (_, hover) = send(WEB_INPUT_MOVE, 0, 0, 0).expect("hover");
    assert_eq!(
        (&hover["button"], &hover["buttons"]),
        (&json!("none"), &json!(0))
    );
    assert!(send(WEB_INPUT_DOWN, 0, 9, 0).is_none());
    let (_, wheel) = send(WEB_INPUT_WHEEL, 0, 0, 0).expect("wheel");
    assert_eq!(wheel["deltaY"], json!(120.0));
    let (_, letter) = send(WEB_INPUT_KEY_DOWN, 2 | 4, 65, 0).expect("letter");
    assert_eq!(
        (&letter["type"], &letter["key"], &letter["modifiers"]),
        (&json!("rawKeyDown"), &json!("a"), &json!(3))
    );
    let (_, enter) = send(WEB_INPUT_KEY_DOWN, 0, 13, 0).expect("enter");
    assert_eq!(
        (&enter["type"], &enter["text"]),
        (&json!("keyDown"), &json!("\r"))
    );
    let (_, typed) = send(WEB_INPUT_CHAR, 0, 0, u32::from('я')).expect("char");
    assert_eq!(typed["text"], json!("я"));
    assert!(send(WEB_INPUT_CHAR, 0, 0, 8).is_none());
    assert!(InputKind::parse(&event(0, 0, 0, 0)).is_none());
}

#[cfg(target_os = "macos")]
#[test]
fn discovery_prefers_the_override_then_the_listed_browsers() {
    use std::path::PathBuf;

    let overridden = crate::discovery::candidates(|name| {
        (name == "BOBS_CHROME_PATH").then(|| "/opt/browser".into())
    });
    let expected = [
        "/opt/browser",
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ]
    .map(PathBuf::from);
    assert_eq!(overridden, expected);
    assert_eq!(crate::discovery::candidates(|_| None), expected[1..]);
}
