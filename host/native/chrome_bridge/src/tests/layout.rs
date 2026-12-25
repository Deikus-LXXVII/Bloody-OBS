use crate::abi::*;
use std::collections::BTreeSet;
use std::mem::{align_of, offset_of, size_of};

macro_rules! layout {
    ($name:ident: $($field:ident),+) => {{
        let type_name = stringify!($name);
        vec![
            format!("sizeof({type_name}) == {}", size_of::<$name>()),
            format!("_Alignof({type_name}) == {}", align_of::<$name>()),
            $(format!(
                "offsetof({type_name}, {}) == {}",
                stringify!($field),
                offset_of!($name, $field)
            ),)+
        ]
    }};
}

fn header_assertions(header: &str, type_name: &str) -> BTreeSet<String> {
    header
        .lines()
        .filter_map(|line| line.strip_prefix("_Static_assert("))
        .filter_map(|line| line.split_once(", \""))
        .map(|(condition, _)| condition.to_owned())
        .filter(|condition| {
            condition.contains(&format!("({type_name})"))
                || condition.contains(&format!("({type_name},"))
        })
        .collect()
}

#[test]
fn rust_layouts_match_the_generated_type_header() {
    let header = include_str!("../../../../include/bloody_host_types.h");
    let layouts = [
        (
            "BhWebDesc",
            layout!(BhWebDesc: engine, w, h, fps, flags, reserved),
        ),
        (
            "BhInput",
            layout!(BhInput: kind, mods, x, y, dx, dy, key, text_utf32),
        ),
        (
            "BhSurface",
            layout!(BhSurface: kind, format, handle, w, h, flags, reserved),
        ),
    ];
    for (type_name, rust) in layouts {
        let expected = header_assertions(header, type_name);
        assert!(!expected.is_empty(), "{type_name} missing from header");
        assert_eq!(rust.into_iter().collect::<BTreeSet<_>>(), expected);
    }
}

#[cfg(unix)]
#[test]
fn c_compiler_agrees_on_host_structs_and_constants() {
    use std::process::Command;

    let expected: Vec<String> = [
        layout!(BhWebHost: abi, reserved, ctx, frame, audio, event, now_ns),
        layout!(BhWebEngine: abi, engine, open, command, input, tick, close, shutdown),
        vec![
            format!("BH_ABI_VERSION == {BH_ABI_VERSION}"),
            format!("BH_ENGINE_CHROME == {BH_ENGINE_CHROME}"),
            format!("BH_SURFACE_IOSURFACE == {BH_SURFACE_IOSURFACE}"),
            format!("BH_EV_WEB_STATE == {BH_EV_WEB_STATE}"),
            format!("BH_WEB_STATE_LOADING == {WEB_STATE_LOADING}"),
            format!("BH_WEB_STATE_READY == {WEB_STATE_READY}"),
            format!("BH_WEB_STATE_FAILED == {WEB_STATE_FAILED}"),
            format!("BH_WEB_STATE_CRASHED == {WEB_STATE_CRASHED}"),
            format!("BH_WEB_STATE_SUSPENDED == {WEB_STATE_SUSPENDED}"),
            format!("BH_WEB_STATE_ALPHA == {WEB_STATE_ALPHA}"),
            format!("BH_WEB_CMD_RELOAD == {WEB_CMD_RELOAD}"),
            format!("BH_WEB_CMD_NAVIGATE == {WEB_CMD_NAVIGATE}"),
            format!("BH_WEB_CMD_SET_CSS == {WEB_CMD_SET_CSS}"),
            format!("BH_WEB_CMD_EVAL_JS == {WEB_CMD_EVAL_JS}"),
            format!("BH_WEB_CMD_SET_MUTED == {WEB_CMD_SET_MUTED}"),
            format!("BH_WEB_CMD_SET_SUSPENDED == {WEB_CMD_SET_SUSPENDED}"),
            format!("BH_WEB_CMD_PROBE_ALPHA == {WEB_CMD_PROBE_ALPHA}"),
            format!("BH_WEB_INPUT_MOVE == {WEB_INPUT_MOVE}"),
            format!("BH_WEB_INPUT_DOWN == {WEB_INPUT_DOWN}"),
            format!("BH_WEB_INPUT_UP == {WEB_INPUT_UP}"),
            format!("BH_WEB_INPUT_WHEEL == {WEB_INPUT_WHEEL}"),
            format!("BH_WEB_INPUT_KEY_DOWN == {WEB_INPUT_KEY_DOWN}"),
            format!("BH_WEB_INPUT_KEY_UP == {WEB_INPUT_KEY_UP}"),
            format!("BH_WEB_INPUT_CHAR == {WEB_INPUT_CHAR}"),
        ],
    ]
    .concat();
    let prints: String = expected
        .iter()
        .map(|entry| {
            let (expression, _) = entry.split_once(" == ").expect("entry shape");
            format!("printf(\"{expression} == %zu\\n\", (size_t)({expression}));\n")
        })
        .collect();
    let source = format!(
        "#include <stdio.h>\n#include \"bloody_host.h\"\nint main(void) {{\n{prints}return 0;\n}}\n"
    );
    let directory = std::env::temp_dir().join(format!("bloody-abi-probe-{}", std::process::id()));
    std::fs::create_dir_all(&directory).expect("probe directory");
    let source_path = directory.join("probe.c");
    let binary_path = directory.join("probe");
    std::fs::write(&source_path, source).expect("probe source");
    let compiled = Command::new("cc")
        .arg("-I")
        .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../../include"))
        .arg(&source_path)
        .arg("-o")
        .arg(&binary_path)
        .status();
    let output = Command::new(&binary_path).output();
    std::fs::remove_dir_all(&directory).expect("probe cleanup");
    assert!(compiled.expect("C compiler").success());
    let printed = String::from_utf8(output.expect("probe run").stdout).expect("probe output");
    assert_eq!(printed.lines().collect::<Vec<_>>(), expected);
}
