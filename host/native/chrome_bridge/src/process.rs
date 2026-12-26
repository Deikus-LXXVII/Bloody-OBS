use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{fs, io, thread};

pub const PROFILE_PREFIX: &str = "bobs-chrome-";

pub const BROWSER_FLAGS: [&str; 15] = [
    "--headless=new",
    "--use-mock-keychain",
    "--password-store=basic",
    "--remote-debugging-port=0",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-gpu-sandbox",
    "--disable-extensions",
    "--disable-component-update",
    "--disable-background-networking",
    "--disable-sync",
    "--disable-breakpad",
    "--disable-features=Translate,MediaRouter,OptimizationHints",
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
    #[cfg(windows)]
    _job: Option<std::os::windows::io::OwnedHandle>,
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
        #[cfg(windows)]
        let job = job::kill_on_close(&child)
            .map_err(|error| {
                eprintln!("bloody_chrome_bridge: no job object for the browser: {error}");
            })
            .ok();
        let process = Self {
            child,
            #[cfg(windows)]
            _job: job,
            profile,
        };
        let stderr = stderr.ok_or_else(|| io::Error::other("browser stderr is not piped"))?;
        Ok((process, stderr))
    }
}

impl Drop for BrowserProcess {
    fn drop(&mut self) {
        #[cfg(unix)]
        let group = group::led_by_unreaped(self.child.id());
        #[cfg(unix)]
        if let Some(group) = group {
            group::force_stop(group);
        }
        if let Err(error) = self.child.kill() {
            eprintln!(
                "bloody_chrome_bridge: could not stop browser {} using {}: {error}",
                self.child.id(),
                self.profile.path.display()
            );
        }
        if let Err(error) = self.child.wait() {
            eprintln!(
                "bloody_chrome_bridge: could not wait for browser {} using {}: {error}",
                self.child.id(),
                self.profile.path.display()
            );
        }
        #[cfg(unix)]
        if let Some(group) = group {
            group::await_exit(group);
        }
    }
}

#[cfg(unix)]
mod group {
    use std::thread;
    use std::time::Duration;

    const PROBE_ONLY: i32 = 0;
    const FORCE_STOP: i32 = 9;
    const EXIT_PROBES: u32 = 100;
    const EXIT_PAUSE: Duration = Duration::from_millis(5);

    extern "C" {
        fn kill(process: i32, signal: i32) -> i32;
    }

    pub fn led_by_unreaped(leader: u32) -> Option<i32> {
        i32::try_from(leader).ok().filter(|group| *group > 1)
    }

    pub fn force_stop(group: i32) {
        unsafe { kill(-group, FORCE_STOP) };
    }

    pub fn await_exit(group: i32) {
        for _ in 0..EXIT_PROBES {
            if unsafe { kill(-group, PROBE_ONLY) } != 0 {
                return;
            }
            thread::sleep(EXIT_PAUSE);
        }
        eprintln!("bloody_chrome_bridge: browser process group {group} has not exited");
    }
}

#[cfg(windows)]
mod job {
    use std::ffi::c_void;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::process::Child;

    const EXTENDED_LIMIT_INFORMATION: i32 = 9;
    const KILL_ON_JOB_CLOSE: u32 = 0x2000;

    #[repr(C)]
    #[derive(Default)]
    struct BasicLimits {
        per_process_user_time_limit: i64,
        per_job_user_time_limit: i64,
        limit_flags: u32,
        minimum_working_set_size: usize,
        maximum_working_set_size: usize,
        active_process_limit: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
    }

    #[repr(C)]
    #[derive(Default)]
    struct ExtendedLimits {
        basic: BasicLimits,
        io_counters: [u64; 6],
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory_used: usize,
        peak_job_memory_used: usize,
    }

    #[cfg(target_pointer_width = "64")]
    const _: () = assert!(std::mem::size_of::<ExtendedLimits>() == 144);

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateJobObjectW(attributes: *const c_void, name: *const u16) -> *mut c_void;
        fn SetInformationJobObject(
            job: *mut c_void,
            class: i32,
            information: *const c_void,
            length: u32,
        ) -> i32;
        fn AssignProcessToJobObject(job: *mut c_void, process: *mut c_void) -> i32;
    }

    fn checked(succeeded: i32) -> io::Result<()> {
        if succeeded == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn kill_on_close(child: &Child) -> io::Result<OwnedHandle> {
        let raw = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
        if raw.is_null() {
            return Err(io::Error::last_os_error());
        }
        let job = unsafe { OwnedHandle::from_raw_handle(raw.cast()) };
        let mut limits = ExtendedLimits::default();
        limits.basic.limit_flags = KILL_ON_JOB_CLOSE;
        checked(unsafe {
            SetInformationJobObject(
                raw,
                EXTENDED_LIMIT_INFORMATION,
                std::ptr::from_ref(&limits).cast(),
                std::mem::size_of::<ExtendedLimits>() as u32,
            )
        })?;
        checked(unsafe { AssignProcessToJobObject(raw, child.as_raw_handle().cast()) })?;
        Ok(job)
    }
}
