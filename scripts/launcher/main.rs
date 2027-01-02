#!/usr/bin/env rust-script
//! The app's launchd supervisor. LaunchServices owns the core, we own the brain.
//! Build with rustc --edition=2021 and test with rust-script --test main.rs.

use std::env;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, ExitStatus};
use std::thread::sleep;
use std::time::{Duration, Instant};

const AGENT: &str = "com.mcmonad.agent";
const CORE_LOG: &str = "mcmonad-core.log";
const CORE_EXE: &str = "Contents/MacOS/mcmonad-core";
const BRAIN_LOG: &str = "mcmonad.log";
const LAUNCHER_LOG: &str = "mcmonad-launcher.log";

fn require_success(action: &str, status: ExitStatus) -> io::Result<()> {
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other(format!("{action} returned {status}")))
    }
}

fn date(format: &str) -> io::Result<String> {
    let out = Command::new("/bin/date").arg(format).output()?;
    require_success("Local clock query", out.status)?;
    Ok(String::from_utf8_lossy(&out.stdout).trim().into())
}

macro_rules! log {
    ($($arg:tt)*) => {{
        let time = crate::date("+%H:%M:%S").unwrap_or_else(|e| format!("time unavailable ({e})"));
        let _ = writeln!(io::stderr(), "[mcmonad-launcher] {time} {}", format_args!($($arg)*));
    }};
}

mod agent;
#[path = "../build_id.rs"]
pub mod build_id;
mod darwin;
mod installation;
mod logs;
use build_id::{no_follow, regular, O_NONBLOCK};
use logs::rotate;

fn path_var(name: &str) -> Option<PathBuf> {
    env::var_os(name).filter(|p| !p.is_empty()).map(PathBuf::from)
}

// Stamps and log generations use canonical positive decimals.
fn positive(digits: &str) -> Option<u32> {
    match digits.as_bytes().first() {
        Some(b'1'..=b'9') => digits.parse().ok(),
        _ => None,
    }
}

// Read only a small, regular decimal stamp. Two malformed stamps must never
// select a custom executable just because their bytes agree.
fn number(path: &Path) -> io::Result<u32> {
    // A FIFO in place of the user's stamp must not block supervision.
    // A Nix protocol stamp can be a symlink. Its target must be a regular file.
    let file = File::options().read(true).custom_flags(O_NONBLOCK).open(path)?;
    let mut text = String::new();
    regular(file, "A stamp")?.take(65).read_to_string(&mut text)?;
    positive(text.strip_suffix('\n').unwrap_or(&text)).ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidData, "Expected a positive decimal stamp of at most 64 bytes")
    })
}

enum Configuration {
    Minimal,
    Desktop(Option<File>),
}

struct App {
    home: PathBuf,
    contents: PathBuf,
    open: PathBuf,
    launchctl: PathBuf,
}

impl App {
    // Activation swaps the pair in this directory and recompiles before
    // releasing it. A relaunch waits until both halves agree again.
    fn installation(&self) -> io::Result<File> {
        let dir = self
            .contents
            .ancestors()
            .nth(2)
            .ok_or_else(|| io::Error::other("Expected an application with a parent directory"))?;
        let handle = File::open(dir)?;
        handle.try_lock_shared()?;
        Ok(handle)
    }

    // Hold a shared lock from reading the stamp through spawn. A custom
    // compiler makes the executable and stamp visible in two renames.
    fn configuration(&self, minimal: bool) -> io::Result<Configuration> {
        if minimal || self.contents.join("Resources/minimal").try_exists()? {
            return Ok(Configuration::Minimal);
        }
        let path = self.home.join(".config/mcmonad/.recompile.lock");
        let file = match private_file().create(true).read(true).write(true).open(path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Configuration::Desktop(None)),
            result => regular(result?, "The configuration lock")?,
        };
        file.try_lock_shared()?;
        Ok(Configuration::Desktop(Some(file)))
    }

    // Reconsider Mod-q's output every time the brain restarts. Minimal
    // bundles must be isolated even when launched from a full user's shell.
    fn brain(&self, config: &Configuration) -> Command {
        let bundled = self.contents.join("MacOS/mcmonad");
        let Configuration::Desktop(lock) = config else {
            let mut cmd = Command::new(bundled);
            cmd.env_remove("MCMONAD_HASKELL_BIN").env_remove("MCMONAD_GHC");
            return cmd;
        };
        let mut bin = path_var("MCMONAD_HASKELL_BIN").unwrap_or(bundled);
        let custom = self.home.join(format!(".config/mcmonad/mcmonad-{}-darwin", env::consts::ARCH));
        if lock.is_some() && installation::image(&custom).is_ok() {
            let resources = self.contents.join("Resources");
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
        if path_var("MCMONAD_GHC").is_none() && installation::image(&compiler).is_ok() {
            log!("Using the bundled GHC");
            cmd.env("MCMONAD_GHC", compiler);
        }
        cmd
    }
}

fn private_file() -> OpenOptions {
    let mut opts = no_follow();
    opts.mode(0o600);
    opts
}

fn append(path: &Path) -> io::Result<File> {
    regular(private_file().create(true).append(true).open(path)?, "A McMonad log or lock")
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

// The waiter is a child, but the sibling process belongs to LaunchServices.
// Pin its executable's location until we have a generation-specific token.
// A slow launch must not stall supervision of the brain.
enum Core {
    Idle,
    Starting(File),
    Running(darwin::Core),
}

impl Core {
    fn observe(&mut self, waiter: Option<&mut Child>, running: &installation::Release) -> io::Result<()> {
        let Self::Starting(_guard) = self else {
            return Ok(());
        };
        let waiting = match waiter {
            Some(child) => child.try_wait()?.is_none(),
            None => false,
        };
        if !waiting {
            // Never discover a new shutdown target after the waiter exits.
            *self = Self::Idle;
        } else if let Some(task) = running.running_core()? {
            *self = Self::Running(task);
            log!("Tracking the running core");
        }
        Ok(())
    }

    fn stop(
        mut self,
        mut waiter: Option<&mut Child>,
        running: &installation::Release,
        deadline: Instant,
    ) -> io::Result<()> {
        // TERM may arrive while LaunchServices is still starting the app.
        loop {
            match self {
                Self::Idle => return Ok(()),
                Self::Running(task) => return task.stop(),
                Self::Starting(_) if Instant::now() >= deadline => {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "Could not identify the starting sibling app within five seconds",
                    ))
                }
                Self::Starting(_) => self.observe(waiter.as_deref_mut(), running)?,
            }
            if matches!(self, Self::Starting(_)) {
                sleep(Duration::from_millis(100));
            }
        }
    }
}

fn reap(child: &mut Child, deadline: Instant) -> io::Result<ExitStatus> {
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok(status);
        }
        if Instant::now() >= deadline {
            child.kill()?;
            child.wait()?;
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "Child did not exit before the shutdown deadline and required forced termination",
            ));
        }
        sleep(Duration::from_millis(100));
    }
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
    mut waiter: Option<&mut Child>,
    identity: Core,
    running: &installation::Release,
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
    attempt("stop the sibling app", identity.stop(waiter.as_deref_mut(), running, deadline));
    if let Some(waiter) = waiter {
        attempt("confirm the sibling app exited", reap(waiter, deadline).map(drop));
    }
    if let Some(child) = brain {
        attempt("confirm the brain exited cleanly", reap(child, deadline).map(drop));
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
        let (installed, running) = self.installed()?;
        let minimal = self.contents.join("Resources/minimal").try_exists()?;
        drop(installed);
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
        let mut identity = Core::Idle;
        let mut paused = false;
        log!("Starting mcmonad-core and mcmonad (haskell)");
        while !darwin::stopping() {
            if Instant::now() >= next_rotation {
                if let Err(e) = date("+%Y%m%d").and_then(|today| rotate(logs, &today, keep)) {
                    log!("Could not rotate the logs. Continuing supervision. {e}");
                }
                next_rotation = Instant::now() + Duration::from_secs(60);
            }
            match self.installed() {
                Err(e) => {
                    if !paused {
                        log!("Waiting for a complete installation before starting any children. {e}");
                    }
                    paused = true;
                }
                Ok((guard, current)) => {
                    if current != running {
                        log!("Installed applications changed. Handing the new pair to launchd");
                        break;
                    }
                    if paused {
                        log!("Installation is ready. Resuming supervision");
                        paused = false;
                    }
                    core.ensure(Instant::now(), || {
                        let pin = guard.try_clone()?;
                        // Create the log privately before open redirects the app.
                        append(&core_log)?;
                        let waiter = Command::new(&self.open)
                            .args(["-W", "--stdout"])
                            .arg(&core_log)
                            .arg("--stderr")
                            .arg(&core_log)
                            .arg("--env")
                            .arg(darwin::supervision())
                            .arg(&running.bundle)
                            .stderr(append(&logs.join(LAUNCHER_LOG))?)
                            .spawn()?;
                        identity = Core::Starting(pin);
                        Ok(waiter)
                    });
                    brain.ensure(Instant::now(), || {
                        let config = self.configuration(minimal)?;
                        let file = append(&logs.join(BRAIN_LOG))?;
                        self.brain(&config).stdout(file.try_clone()?).stderr(file).spawn()
                    });
                }
            }
            for tick in 0..20 {
                if darwin::stopping() {
                    break;
                }
                sleep(Duration::from_millis(100));
                if tick == 0 {
                    if let Err(e) = identity.observe(core.child.as_mut(), &running) {
                        log!("Could not identify the core yet. Retrying. {e}");
                    }
                }
            }
        }
        log!("Shutting down");
        shutdown(brain.child.as_mut(), core.child.as_mut(), identity, &running)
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
        .ancestors()
        .nth(2)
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

#[cfg(test)]
mod tests;
