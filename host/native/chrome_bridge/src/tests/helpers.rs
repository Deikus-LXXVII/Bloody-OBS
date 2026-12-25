use super::harness::ENGINE_IN_USE;
use crate::process::BrowserProcess;
use std::io::{BufRead, BufReader};
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};
use std::sync::PoisonError;
use std::time::{Duration, Instant};

const PROMPT_STOP: Duration = Duration::from_secs(1);

fn is_running(process: &str) -> bool {
    Command::new("kill")
        .args(["-0", process])
        .stderr(Stdio::null())
        .status()
        .expect("kill")
        .success()
}

#[test]
fn stopping_a_browser_stops_its_helpers_at_once() {
    let _exclusive = ENGINE_IN_USE.lock().unwrap_or_else(PoisonError::into_inner);
    for (name, leader_end) in [("waiting", "wait"), ("exited", "exit 0")] {
        let script =
            std::env::temp_dir().join(format!("bobs-helper-browser-{name}-{}", std::process::id()));
        std::fs::write(
            &script,
            format!("#!/bin/sh\nsleep 30 &\necho $! >&2\n{leader_end}\n"),
        )
        .expect("script");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).expect("mode");
        let (browser, stderr) = BrowserProcess::launch(&script).expect("launch");
        let mut helper = String::new();
        BufReader::new(stderr)
            .read_line(&mut helper)
            .expect("helper pid");
        let helper = helper.trim();
        assert!(is_running(helper));
        let stopping = Instant::now();
        drop(browser);
        assert!(
            stopping.elapsed() < PROMPT_STOP,
            "{name}: {:?}",
            stopping.elapsed()
        );
        assert!(!is_running(helper), "{name}: helper {helper} survived");
        std::fs::remove_file(&script).expect("cleanup");
    }
}
