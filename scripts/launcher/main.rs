#!/usr/bin/env rust-script
//! The app's launchd supervisor. LaunchServices owns the core, we own the brain.
//! Build with rustc --edition=2021 and test with rust-script --test main.rs.

use std::env;
use std::ffi::OsStr;
use std::fs::{self, File, OpenOptions, TryLockError};
use std::io::{self, Read, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, ExitStatus, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

const AGENT: &str = "com.mcmonad.agent";
const CORE_LOG: &str = "mcmonad-core.log";
const CORE_EXE: &str = "Contents/MacOS/mcmonad-core";
const BRAIN_LOG: &str = "mcmonad.log";
const LAUNCHER_LOG: &str = "mcmonad-launcher.log";
const O_NONBLOCK: i32 = 0x04;
const O_NOFOLLOW: i32 = 0x0100;

fn date(format: &str) -> io::Result<String> {
    let out = Command::new("/bin/date").arg(format).output()?;
    if !out.status.success() {
        return Err(io::Error::other(format!("Local clock query returned {}", out.status)));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().into())
}

macro_rules! log {
    ($($arg:tt)*) => {{
        let time = date("+%H:%M:%S").unwrap_or_else(|e| format!("time unavailable ({e})"));
        let _ = writeln!(io::stderr(), "[mcmonad-launcher] {time} {}", format_args!($($arg)*));
    }};
}

fn path_var(name: &str) -> Option<PathBuf> {
    env::var_os(name).filter(|p| !p.is_empty()).map(PathBuf::from)
}

fn executable(path: &Path) -> bool {
    path.metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

// Read only a small, regular decimal stamp. Two malformed stamps must never
// select a custom executable just because their bytes agree.
fn number(path: &Path) -> io::Result<u32> {
    // A FIFO in place of the user's stamp must not block supervision.
    let file = File::options().read(true).custom_flags(O_NONBLOCK).open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "A stamp must be a regular file"));
    }
    let mut text = String::new();
    file.take(65).read_to_string(&mut text)?;
    let digits = text.trim();
    if text.len() <= 64 && digits.bytes().all(|b| b.is_ascii_digit()) {
        if let Ok(n @ 1..) = digits.parse() {
            return Ok(n);
        }
    }
    Err(io::Error::new(io::ErrorKind::InvalidData, "Expected a positive decimal stamp of at most 64 bytes"))
}

struct App {
    home: PathBuf,
    contents: PathBuf,
    open: PathBuf,
    launchctl: PathBuf,
}

impl App {
    // Reconsider Mod-q's output every time the brain restarts. Minimal
    // bundles must be isolated even when launched from a full user's shell.
    fn brain(&self, minimal: bool) -> io::Result<Command> {
        let bundled = self.contents.join("MacOS/mcmonad");
        let resources = self.contents.join("Resources");
        if minimal || resources.join("minimal").try_exists()? {
            let mut cmd = Command::new(bundled);
            cmd.env_remove("MCMONAD_HASKELL_BIN").env_remove("MCMONAD_GHC");
            return Ok(cmd);
        }
        let mut bin = path_var("MCMONAD_HASKELL_BIN").unwrap_or(bundled);
        let custom = self.home.join(format!(".config/mcmonad/mcmonad-{}-darwin", env::consts::ARCH));
        if executable(&custom) {
            match (number(&custom.with_extension("proto")), number(&resources.join("protocol-version"))) {
                (Ok(a), Ok(b)) if a == b => {
                    log!("Using the custom binary for protocol {a}");
                    bin = custom;
                }
                (Ok(a), Ok(b)) => log!("Custom protocol {a} differs from {b}. Using the default brain"),
                (Err(e), _) => {
                    log!("Custom binary lacks a usable protocol stamp. Using the default brain. {e}")
                }
                (_, Err(e)) => log!("Bundle lacks a usable protocol stamp. Using the default brain. {e}"),
            }
        }
        let mut cmd = Command::new(bin);
        let compiler = self.contents.join("MacOS/mcmonad-ghc");
        if path_var("MCMONAD_GHC").is_none() && executable(&compiler) {
            log!("Using the bundled GHC");
            cmd.env("MCMONAD_GHC", compiler);
        }
        Ok(cmd)
    }
}

fn private_file() -> OpenOptions {
    let mut opts = File::options();
    opts.mode(0o600).custom_flags(O_NOFOLLOW | O_NONBLOCK);
    opts
}

fn append(path: &Path) -> io::Result<File> {
    let file = private_file().create(true).append(true).open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Logs and locks require regular files"));
    }
    Ok(file)
}

fn rotate_one(dir: &Path, name: &str, keep: u32) -> io::Result<()> {
    let file = dir.join(name);
    if !file.try_exists()? {
        return Ok(());
    }
    let source = private_file().read(true).write(true).open(file)?;
    // Enumerate only generations that exist. A large retention setting
    // cannot make startup probe billions of missing files.
    let mut generations = Vec::new();
    let prefix = format!("{name}.");
    for entry in fs::read_dir(dir)? {
        let base = entry?.file_name();
        let Some(suffix) = base.to_str().and_then(|s| s.strip_prefix(&prefix)) else {
            continue;
        };
        if let Ok(n @ 1..) = suffix.parse::<u32>() {
            if suffix == n.to_string() {
                generations.push(n);
            }
        }
    }
    generations.sort_unstable();
    for n in generations.into_iter().rev() {
        let old = dir.join(format!("{name}.{n}"));
        if n >= keep {
            fs::remove_file(old)?;
        } else {
            fs::rename(old, dir.join(format!("{name}.{}", n + 1)))?;
        }
    }

    // All three writers hold append descriptors across midnight. Preserve
    // their inode and truncate it only after a successful copy.
    let mut dest = private_file().write(true).create_new(true).open(dir.join(format!("{name}.1")))?;
    io::copy(&mut (&source).take(source.metadata()?.len()), &mut dest)?;
    source.set_len(0)
}

fn rotate(dir: &Path, today: &str, keep: u32) -> io::Result<()> {
    let marker = dir.join(".mcmonad-logrotate-day");
    if marker.try_exists()? && number(&marker).is_ok_and(|day| day.to_string() == today) {
        return Ok(());
    }
    // Claim the day before shifting any history. A partial rotation must
    // not age the other logs again on every retry or launchd restart.
    writeln!(private_file().write(true).create(true).truncate(true).open(marker)?, "{today}")?;
    for name in [CORE_LOG, BRAIN_LOG, LAUNCHER_LOG] {
        rotate_one(dir, name, keep)?;
    }
    log!("Rotated logs for {today} (retaining {keep} day(s))");
    Ok(())
}

// Both slots are ordinary children. For the core the child is /usr/bin/open
// -W, which waits for the LS application to exit even if it was already open.
// Never exec the core directly: doing so changes the TCC responsible process.
struct Service {
    name: &'static str,
    child: Option<Child>,
    next: Instant,
    interval: Duration,
}

impl Service {
    fn new(name: &'static str) -> Self {
        Self { name, child: None, next: Instant::now(), interval: Duration::ZERO }
    }

    // A single restart keeps the normal two-second cadence. Repeated
    // failures back off independently until a process stays alive for a
    // whole interval. Keep checking for repairs while this agent is loaded.
    fn ensure(&mut self, now: Instant, start: impl FnOnce() -> io::Result<Child>) {
        let name = self.name;
        if let Some(child) = &mut self.child {
            match child.try_wait() {
                Ok(None) => {
                    if now >= self.next {
                        self.interval = Duration::ZERO;
                    }
                    return;
                }
                Ok(Some(status)) => {
                    self.child = None;
                    log!("{name} exited with {status}. Scheduling restart");
                }
                Err(e) => {
                    log!("Could not check {name}. Will retry without launching a duplicate. {e}");
                    return;
                }
            }
        }
        if now < self.next || darwin::stopping() {
            return;
        }
        self.interval = (self.interval * 2).clamp(Duration::from_secs(2), Duration::from_secs(30));
        self.next = now + self.interval;
        match start() {
            Ok(child) => self.child = Some(child),
            Err(e) => log!("Could not start {name}. Retrying in {} seconds. {e}", self.interval.as_secs()),
        }
    }
}

// The waiter can exit independently of the app. A captured generation is
// still the right shutdown target even after an upgrade or waiter exit.
fn stop_core(
    waiter: &mut Child,
    identity: Option<darwin::Core>,
    executable: &Path,
    deadline: Instant,
) -> io::Result<()> {
    if let Some(task) = identity {
        return task.stop();
    }
    // TERM may arrive while LaunchServices is still starting the app.
    // Without a captured identity, never search past the waiter's lifetime.
    while waiter.try_wait()?.is_none() {
        if Instant::now() >= deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "Could not identify the starting sibling app within five seconds",
            ));
        }
        if let Some(task) = darwin::core_at(executable)? {
            return task.stop();
        }
        sleep(Duration::from_millis(100));
    }
    Ok(())
}

fn reap(child: &mut Child, deadline: Instant) -> io::Result<()> {
    while child.try_wait()?.is_none() {
        if Instant::now() >= deadline {
            child.kill()?;
            child.wait()?;
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "Child required forced termination after five seconds",
            ));
        }
        sleep(Duration::from_millis(100));
    }
    Ok(())
}

#[derive(Debug)]
struct ShutdownFailures(Vec<(&'static str, io::Error)>);

impl std::error::Error for ShutdownFailures {}

impl std::fmt::Display for ShutdownFailures {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        for (action, cause) in &self.0 {
            write!(f, "Could not {action}. {cause}. ")?;
        }
        Ok(())
    }
}

// Ask both sides to stop before waiting for either. A failure to stop
// one side must never skip cleanup of the other or lose its cause.
fn shutdown(
    mut brain: Option<&mut Child>,
    waiter: Option<&mut Child>,
    identity: Option<darwin::Core>,
    executable: &Path,
) -> io::Result<()> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut errors = Vec::new();
    let mut attempt = |action, result| {
        if let Err(e) = result {
            errors.push((action, e));
        }
    };
    if let Some(child) = &mut brain {
        attempt("ask the brain to save and quit", darwin::signal_child(child, darwin::TERM));
    }
    if let Some(waiter) = waiter {
        attempt("stop the sibling app", stop_core(waiter, identity, executable, deadline));
        attempt("confirm the sibling app exited", reap(waiter, deadline));
    }
    if let Some(child) = brain {
        attempt("confirm the brain exited cleanly", reap(child, deadline));
    }
    if errors.is_empty() {
        Ok(())
    } else {
        Err(io::Error::other(ShutdownFailures(errors)))
    }
}

impl App {
    fn daemon(&self, logs: &Path) -> io::Result<()> {
        let lock = append(&logs.join(".mcmonad-launcher.lock"))?;
        match lock.try_lock() {
            Ok(()) => (),
            Err(TryLockError::WouldBlock) => {
                log!("A supervisor is already running");
                return Ok(());
            }
            Err(TryLockError::Error(e)) => return Err(e),
        }
        darwin::listen()?;
        let app = path_var("MCMONAD_CORE_APP").unwrap_or_else(|| self.contents.join("../../MCMonadCore.app"));
        let minimal = self.contents.join("Resources/minimal").try_exists()?;
        let core_log = logs.join(CORE_LOG);
        let keep = match env::var("MCMONAD_LOG_RETAIN_DAYS").unwrap_or_default().as_str() {
            "" => 2,
            n => n.parse().ok().filter(|n| *n > 0).unwrap_or_else(|| {
                log!("Log retention must be a positive number of days. Using two days");
                2
            }),
        };
        let mut next_rotation = Instant::now();
        let mut core = Service::new("mcmonad-core");
        let mut brain = Service::new("mcmonad");
        let mut identity = None;
        let mut executable_path = PathBuf::new();
        log!("Starting mcmonad-core and mcmonad (haskell)");
        while !darwin::stopping() {
            if Instant::now() >= next_rotation {
                if let Err(e) = date("+%Y%m%d").and_then(|today| rotate(logs, &today, keep)) {
                    log!("Could not rotate the logs. Continuing supervision. {e}");
                }
                next_rotation = Instant::now() + Duration::from_secs(60);
            }
            core.ensure(Instant::now(), || {
                identity = None;
                let bundle = app.canonicalize()?;
                executable_path = bundle.join(CORE_EXE);
                if !executable(&executable_path) {
                    return Err(io::Error::other("The sibling app needs an executable mcmonad-core"));
                }
                // Create the log privately before open redirects the app.
                append(&core_log)?;
                Command::new(&self.open)
                    .args(["-W", "--stdout"])
                    .arg(&core_log)
                    .arg("--stderr")
                    .arg(&core_log)
                    .arg(bundle)
                    .stderr(append(&logs.join(LAUNCHER_LOG))?)
                    .spawn()
            });
            brain.ensure(Instant::now(), || {
                let file = append(&logs.join(BRAIN_LOG))?;
                self.brain(minimal)?.stdout(file.try_clone()?).stderr(file).spawn()
            });
            for tick in 0..20 {
                if darwin::stopping() {
                    break;
                }
                sleep(Duration::from_millis(100));
                // Home Manager replaces the executable before signalling the
                // launcher. Capture the running generation while its inode
                // still has this path. An audit token also guards pid reuse.
                if tick == 0 && core.child.is_some() && identity.is_none() {
                    match darwin::core_at(&executable_path) {
                        Ok(Some(task)) => {
                            identity = Some(task);
                            log!("Tracking the running core");
                        }
                        Ok(None) => (),
                        Err(e) => log!("Could not identify the core yet. Retrying. {e}"),
                    }
                }
            }
        }
        log!("Shutting down");
        shutdown(brain.child.as_mut(), core.child.as_mut(), identity, &executable_path)
    }
}

fn xml(path: &Path) -> io::Result<String> {
    let text = path
        .to_str()
        .filter(|s| s.chars().all(|c| !c.is_control()))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "launchd needs a valid XML path"))?;
    Ok(text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;"))
}

fn plist(launcher: &Path, log: &Path) -> io::Result<String> {
    let launcher = xml(launcher)?;
    let log = xml(log)?;
    Ok(format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>Label</key><string>{AGENT}</string>
    <key>ProgramArguments</key>
    <array><string>{launcher}</string><string>--daemon</string></array>
    <key>KeepAlive</key><true/>
    <key>RunAtLoad</key><true/>
    <key>StandardOutPath</key><string>{log}</string>
    <key>StandardErrorPath</key><string>{log}</string>
</dict></plist>
"#
    ))
}

fn check(action: &str, status: ExitStatus) -> io::Result<()> {
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other(format!("launchctl {action} returned {status}")))
    }
}

impl App {
    fn run(&self, mode: Option<&OsStr>) -> io::Result<()> {
        let library = self.home.join("Library");
        let agents = library.join("LaunchAgents");
        let file = agents.join(format!("{AGENT}.plist"));
        let logs = library.join("Logs");
        let domain = format!("gui/{}", darwin::uid());
        let target = format!("{domain}/{AGENT}");
        let loaded = |label: &str| -> io::Result<bool> {
            let status = Command::new(&self.launchctl)
                .arg("print")
                .arg(format!("{domain}/{label}"))
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()?;
            // 113 (service absent) and ESRCH are expected on a first install.
            match status.code() {
                Some(3 | 113) => Ok(false),
                _ => check("print", status).map(|_| true),
            }
        };
        let bootout =
            || check("bootout", Command::new(&self.launchctl).arg("bootout").arg(&target).status()?);
        let install = match mode.unwrap_or_default().to_str() {
            Some("--daemon") => false,
            Some("--install") => true,
            Some("--uninstall") => {
                if loaded(AGENT)? {
                    bootout()?;
                }
                if file.try_exists()? {
                    fs::remove_file(file)?;
                }
                log!("Removed launchd agent");
                return Ok(());
            }
            Some(s) if s.is_empty() || s.starts_with("-psn_") => {
                // Finder may reopen a copy already started by Home Manager.
                if loaded(AGENT)? || loaded("org.nix-community.home.mcmonad")? {
                    return Ok(());
                }
                !file.try_exists()?
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Use --daemon, --install, --uninstall or no argument",
                ))
            }
        };
        fs::create_dir_all(&logs)?;
        if !install {
            return self.daemon(&logs);
        }

        fs::create_dir_all(&agents)?;
        let text = plist(&self.contents.join("MacOS/mcmonad-launcher"), &logs.join(LAUNCHER_LOG))?;
        let temp = file.with_extension(format!("{}.tmp", std::process::id()));
        let mut writer = private_file().write(true).create_new(true).open(&temp)?;
        if let Err(e) = writer.write_all(text.as_bytes()).and_then(|_| fs::rename(&temp, &file)) {
            if let Err(cleanup) = fs::remove_file(temp) {
                log!("Could not remove the unfinished launch agent. {cleanup}");
            }
            return Err(e);
        }
        if loaded(AGENT)? {
            bootout()?;
        }
        let status = Command::new(&self.launchctl).arg("bootstrap").arg(domain).arg(file).status()?;
        check("bootstrap", status)?;
        log!("Installed and loaded launchd agent");
        Ok(())
    }
}

fn launch() -> io::Result<()> {
    let home = path_var("HOME")
        .filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("An absolute HOME is required for the per-user launch agent"))?;
    let launcher = env::current_exe()?;
    if !launcher.ends_with("Contents/MacOS/mcmonad-launcher") {
        return Err(io::Error::other("The launcher must run from the installed MCMonad.app"));
    }
    let contents = launcher
        .parent()
        .and_then(Path::parent)
        .ok_or_else(|| io::Error::other("Run the launcher inside MCMonad.app/Contents/MacOS"))?;
    App {
        home,
        contents: contents.to_owned(),
        open: "/usr/bin/open".into(),
        launchctl: "/bin/launchctl".into(),
    }
    .run(env::args_os().nth(1).as_deref())
}

fn main() -> ExitCode {
    match launch() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            log!("Launcher operation failed. Check the installation and launchd agent before retrying. {e}");
            ExitCode::FAILURE
        }
    }
}

// Darwin's libproc includes the process generation in an audit token. A pid
// alone could have been reused between checking the executable and signalling.
mod darwin {
    use std::ffi::{c_char, CString};
    use std::io;
    use std::mem::{size_of, size_of_val};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::process::Child;
    use std::sync::atomic::{AtomicBool, Ordering};

    pub const INT: i32 = 2;
    pub const TERM: i32 = 15;
    const PROC_UID_ONLY: u32 = 4;
    const TASK_AUDIT_TOKEN: u32 = 15;
    type AuditToken = [u32; 8];

    unsafe extern "C" {
        fn getuid() -> u32;
        fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
        fn kill(pid: i32, sig: i32) -> i32;
        fn proc_listpidspath(
            kind: u32,
            uid: u32,
            path: *const c_char,
            flags: u32,
            pids: *mut i32,
            bytes: i32,
        ) -> i32;
        static mach_task_self_: u32;
        fn task_name_for_pid(task: u32, pid: i32, name: *mut u32) -> i32;
        fn task_info(name: u32, flavor: u32, token: *mut u32, words: *mut u32) -> i32;
        fn mach_port_deallocate(task: u32, name: u32) -> i32;
        fn proc_pidpath_audittoken(token: *mut AuditToken, path: *mut u8, bytes: u32) -> i32;
        fn proc_signal_with_audittoken(token: *mut AuditToken, sig: i32) -> i32;
    }

    pub fn uid() -> u32 {
        // SAFETY: getuid has no preconditions.
        unsafe { getuid() }
    }

    static STOP: AtomicBool = AtomicBool::new(false);

    extern "C" fn request_stop(_: i32) {
        STOP.store(true, Ordering::Relaxed);
    }

    pub fn stopping() -> bool {
        STOP.load(Ordering::Relaxed)
    }

    pub fn listen() -> io::Result<()> {
        for sig in [TERM, INT] {
            // SAFETY: request_stop only performs a lock-free atomic store.
            if unsafe { signal(sig, request_stop) } == usize::MAX {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }

    pub fn signal_child(child: &mut Child, sig: i32) -> io::Result<()> {
        if child.try_wait()?.is_none() {
            // SAFETY: this process owns the unreaped child. Its positive pid is
            // reserved until the next wait, even if it exits in the meantime.
            if unsafe { kill(child.id() as i32, sig) } != 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }

    pub struct Core(AuditToken);

    impl Core {
        pub fn stop(mut self) -> io::Result<()> {
            // SAFETY: the kernel checks this specific task generation.
            if unsafe { proc_signal_with_audittoken(&mut self.0, TERM) } != 0 {
                let err = io::Error::last_os_error();
                // ESRCH means this generation already exited.
                if err.raw_os_error() != Some(3) {
                    return Err(err);
                }
            }
            Ok(())
        }
    }

    pub fn core_at(executable: &Path) -> io::Result<Option<Core>> {
        let path = executable.as_os_str().as_bytes();
        let path_c = CString::new(path)?;
        let mut pids = [0; 64];
        // SAFETY: the output capacity is in bytes.
        let count = unsafe {
            proc_listpidspath(
                PROC_UID_ONLY,
                uid(),
                path_c.as_ptr(),
                0,
                pids.as_mut_ptr(),
                size_of_val(&pids[..]) as i32,
            )
        };
        if count < 0 {
            return Err(io::Error::last_os_error());
        }

        if count as usize >= size_of_val(&pids[..]) {
            return Err(io::Error::other(
                "Too many references to the sibling executable to identify one running copy",
            ));
        }
        let mut found = None;
        for &pid in pids.iter().take(count as usize / size_of::<i32>()) {
            let mut name = 0;
            let mut token = [0; 8];
            let mut words = token.len() as u32;
            let mut buf = [0u8; 4096]; // PROC_PIDPATHINFO_MAXSIZE

            // SAFETY: the name right is released after task_info. The token
            // length is in 32-bit words, the path buffer length in bytes.
            unsafe {
                if task_name_for_pid(mach_task_self_, pid, &mut name) != 0 {
                    continue;
                }
                let status = task_info(name, TASK_AUDIT_TOKEN, token.as_mut_ptr(), &mut words);
                mach_port_deallocate(mach_task_self_, name);
                if status != 0 || words != token.len() as u32 {
                    continue;
                }
                let n = proc_pidpath_audittoken(&mut token, buf.as_mut_ptr(), buf.len() as u32);
                if n <= 0 || buf.get(..n as usize) != Some(path) {
                    continue;
                }
                if found.is_some() {
                    return Err(io::Error::other("Multiple copies of this exact sibling executable are running. Refusing to choose one"));
                }
                found = Some(Core(token));
            }
        }
        Ok(found)
    }
}

#[cfg(test)]
mod tests;
