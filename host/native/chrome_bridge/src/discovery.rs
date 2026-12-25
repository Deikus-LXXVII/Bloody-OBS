use std::ffi::OsString;
use std::path::{Path, PathBuf};

pub const PATH_OVERRIDE_VARIABLE: &str = "BOBS_CHROME_PATH";

#[cfg(not(target_os = "windows"))]
const INSTALL_LOCATIONS: &[(&str, &str)] = &[
    (
        "/Applications",
        "Google Chrome.app/Contents/MacOS/Google Chrome",
    ),
    ("/Applications", "Chromium.app/Contents/MacOS/Chromium"),
    (
        "/Applications",
        "Brave Browser.app/Contents/MacOS/Brave Browser",
    ),
    (
        "/Applications",
        "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ),
];

#[cfg(target_os = "windows")]
const INSTALL_LOCATIONS: &[(&str, &str)] = &[
    ("ProgramFiles", r"Google\Chrome\Application\chrome.exe"),
    ("ProgramFiles(x86)", r"Google\Chrome\Application\chrome.exe"),
    ("LOCALAPPDATA", r"Google\Chrome\Application\chrome.exe"),
    ("ProgramFiles", r"Chromium\Application\chrome.exe"),
    ("LOCALAPPDATA", r"Chromium\Application\chrome.exe"),
    (
        "ProgramFiles",
        r"BraveSoftware\Brave-Browser\Application\brave.exe",
    ),
    (
        "LOCALAPPDATA",
        r"BraveSoftware\Brave-Browser\Application\brave.exe",
    ),
    (
        "ProgramFiles(x86)",
        r"Microsoft\Edge\Application\msedge.exe",
    ),
    ("ProgramFiles", r"Microsoft\Edge\Application\msedge.exe"),
];

fn resolve_root(root: &str, environment: &impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    if cfg!(target_os = "windows") {
        environment(root).map(PathBuf::from)
    } else {
        Some(PathBuf::from(root))
    }
}

pub fn candidates(environment: impl Fn(&str) -> Option<OsString>) -> Vec<PathBuf> {
    let requested = environment(PATH_OVERRIDE_VARIABLE)
        .filter(|path| !path.is_empty())
        .map(PathBuf::from);
    let installed = INSTALL_LOCATIONS
        .iter()
        .filter_map(|(root, relative)| Some(resolve_root(root, &environment)?.join(relative)));
    requested.into_iter().chain(installed).collect()
}

#[cfg(unix)]
fn is_launchable(path: &Path) -> bool {
    use std::ffi::{c_char, c_int, CString};
    use std::os::unix::ffi::OsStrExt;

    const X_OK: c_int = 1;

    extern "C" {
        fn access(path: *const c_char, mode: c_int) -> c_int;
    }

    if !path.metadata().is_ok_and(|metadata| metadata.is_file()) {
        return false;
    }
    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe { access(c_path.as_ptr(), X_OK) == 0 }
}

#[cfg(not(unix))]
fn is_launchable(path: &Path) -> bool {
    path.is_file()
}

pub fn first_launchable(paths: impl IntoIterator<Item = PathBuf>) -> Option<PathBuf> {
    paths.into_iter().find(|path| is_launchable(path))
}

pub fn find_browser() -> Option<PathBuf> {
    first_launchable(candidates(|name| std::env::var_os(name)))
}
