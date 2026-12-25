use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{fs, io, thread};

pub const PROFILE_PREFIX: &str = "bobs-chrome-";

const BROWSER_FLAGS: [&str; 9] = [
    "--headless=new",
    "--use-mock-keychain",
    "--password-store=basic",
    "--remote-debugging-port=0",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-gpu-sandbox",
];
const REMOVAL_ATTEMPTS: u32 = 80;
const REMOVAL_PAUSE: Duration = Duration::from_millis(25);

static NEXT_PROFILE: AtomicU64 = AtomicU64::new(1);

struct TemporaryProfile {
    path: PathBuf,
}

impl TemporaryProfile {
    fn create() -> io::Result<Self> {
        let nanoseconds = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_nanos());
        let name = format!(
            "{PROFILE_PREFIX}{}-{}-{nanoseconds:x}",
            std::process::id(),
            NEXT_PROFILE.fetch_add(1, Ordering::Relaxed),
        );
        let path = std::env::temp_dir().join(name);
        #[cfg_attr(not(unix), allow(unused_mut))]
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(&path)?;
        Ok(Self { path })
    }
}

impl Drop for TemporaryProfile {
    fn drop(&mut self) {
        for _ in 0..REMOVAL_ATTEMPTS {
            match fs::remove_dir_all(&self.path) {
                Ok(()) => return,
                Err(error) if error.kind() == io::ErrorKind::NotFound => return,
                Err(_) => thread::sleep(REMOVAL_PAUSE),
            }
        }
        eprintln!(
            "bloody_chrome_bridge: could not remove {}",
            self.path.display()
        );
    }
}

pub struct BrowserProcess {
    child: Child,
    profile: TemporaryProfile,
}

impl BrowserProcess {
    pub fn launch(executable: &Path) -> io::Result<(Self, ChildStderr)> {
        let profile = TemporaryProfile::create()?;
        let mut profile_argument = std::ffi::OsString::from("--user-data-dir=");
        profile_argument.push(&profile.path);
        let mut command = Command::new(executable);
        command
            .args(BROWSER_FLAGS)
            .arg(profile_argument)
            .arg("about:blank")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let mut child = command.spawn()?;
        let stderr = child.stderr.take();
        let process = Self { child, profile };
        let stderr = stderr.ok_or_else(|| io::Error::other("browser stderr is not piped"))?;
        Ok((process, stderr))
    }
}

impl Drop for BrowserProcess {
    fn drop(&mut self) {
        if let Err(error) = self.child.kill().and_then(|()| self.child.wait()) {
            eprintln!(
                "bloody_chrome_bridge: could not stop browser {} using {}: {error}",
                self.child.id(),
                self.profile.path.display()
            );
        }
        #[cfg(unix)]
        wait_for_helpers(self.child.id());
    }
}

#[cfg(unix)]
fn wait_for_helpers(leader: u32) {
    const PROBE_ONLY: i32 = 0;
    const FORCE_STOP: i32 = 9;
    const HELPER_EXIT_PROBES: u32 = 400;
    const HELPER_EXIT_PAUSE: Duration = Duration::from_millis(5);

    extern "C" {
        fn kill(process: i32, signal: i32) -> i32;
    }

    let Ok(group) = i32::try_from(leader) else {
        return;
    };
    for _ in 0..HELPER_EXIT_PROBES {
        if unsafe { kill(-group, PROBE_ONLY) } != 0 {
            return;
        }
        thread::sleep(HELPER_EXIT_PAUSE);
    }
    unsafe { kill(-group, FORCE_STOP) };
}
