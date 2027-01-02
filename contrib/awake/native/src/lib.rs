//! awake's macOS interpreter: one session, run in the foreground.
//!
//! AI-generated module: model Claude Opus 5.5 (`claude-opus-5-5`); reasoning
//! effort unavailable (not exposed by the harness).
//!
//! [`run_session`] carries out what `awake_core` decides, through a [`Host`]:
//! [`Native`] on a Mac, a fake in the tests. The session writes the lease the
//! root guard reads, locks the screen and turns every display off, then looks
//! at the Mac every few seconds until time, the battery floor or the heat
//! ends it, or it is told to stop. Every reading is a mechanical one (`pmset`,
//! `ioreg`, CoreGraphics, the thermal-pressure notification); every decision
//! is the core's.

use std::ffi::{c_char, c_int, c_void};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use awake_core::{Holder, Lease, Observation, Phase, Report, Session, Thermal, Tick, Want};

/// The lease a session writes and the guard reads.
pub const LEASE: &str = "/Users/Shared/de.memorici.awake/lease";

/// What the session sees of the Mac, apart from the clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MacState {
    pub battery: Option<u8>,
    pub on_ac: bool,
    pub thermal: Thermal,
    pub lid_closed: bool,
    /// Online displays that are not asleep; zero means the Mac is dark.
    pub displays_on: u32,
    pub locked: bool,
}

/// Why a wait was cut short.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Interrupt {
    /// SIGTERM, SIGINT or SIGHUP: someone asked the session to stop.
    Signal,
    /// The program that started it (mcmonad) closed its end of stdin.
    ParentGone,
}

/// Everything a session does to the world.
pub trait Host {
    fn now(&self) -> u64;
    fn observe(&self) -> Result<MacState, String>;
    fn lock(&self) -> Result<(), String>;
    /// Turn every display off.
    fn display_off(&self) -> Result<(), String>;
    /// Write the lease, or remove it with `None`.
    fn lease(&self, lease: Option<Lease>) -> Result<(), String>;
    /// Wait until the guard has taken the lease (removed it), at most
    /// `within`. The guard acts only on a lease whose holder is alive, so a
    /// session that asks for sleep stays until it has.
    fn lease_taken(&self, within: Duration) -> bool;
    fn sleep_disabled(&self) -> Result<bool, String>;
    fn holders(&self) -> Vec<Holder>;
    /// The pid of another live session holding the lease, if there is one.
    fn other_session(&self) -> Option<u32>;
    fn log(&self, line: &str);
    /// Wait, unless interrupted.
    fn wait(&self, d: Duration) -> Result<(), Interrupt>;
    fn report(&self, r: &Report);
}

/// How the loop is paced.
#[derive(Clone, Copy, Debug)]
pub struct Pace {
    pub every: Duration,
    /// Ticks the guard has to take hold before the session gives up on it.
    pub guard_grace: u32,
    /// How long to give a lock before looking whether it took.
    pub lock_settle: Duration,
    /// How many `lock_settle` waits a lock has to show up.
    pub lock_checks: u32,
}

pub const NATIVE_PACE: Pace =
    Pace { every: Duration::from_secs(5), guard_grace: 3, lock_settle: Duration::from_secs(1), lock_checks: 5 };

/// How a session finished, for the exit status.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    Ended,
    Refused,
    Failed,
}

impl Outcome {
    pub fn code(self) -> i32 {
        match self {
            Self::Ended => 0,
            Self::Failed => 1,
            Self::Refused => 2,
        }
    }
}

const GUARD_MISSING: &str = "the guard is not keeping the Mac awake: allow MCMonadCore in System Settings > General > Login Items & Extensions";
const GUARD_ANSWER: Duration = Duration::from_secs(10);

/// Run one session to its end.
pub fn run_session(host: &impl Host, pace: Pace, minutes: u64, floor: u8) -> Outcome {
    if let Some(pid) = host.other_session() {
        return finish(host, Outcome::Refused, already_running(pid), None);
    }
    let o = match observe(host) {
        Ok(o) => o,
        Err(e) => return finish(host, Outcome::Failed, format!("could not look at the Mac: {e}"), None),
    };
    let session = match awake_core::start(&o, minutes, floor) {
        Ok(s) => s,
        Err(e) => return finish(host, Outcome::Refused, e.to_string(), None),
    };
    let request = |want| Some(session.lease(std::process::id(), want, host.now()));
    if let Err(e) = host.lease(request(Want::Awake)) {
        return finish(host, Outcome::Failed, format!("writing the lease failed: {e}"), None);
    }
    host.log(&format!("start {session:?}"));

    // The guard taking a sleep request is the only transfer of ownership.
    let update_lease = |next| host.lease(next).inspect_err(|e| host.log(&format!("lease {e}"))).is_ok();
    let (outcome, line, warning) = match keep_awake(host, pace, &session, &o) {
        Ok(Sleep(reason)) => {
            let problem = if !update_lease(request(Want::Sleep)) {
                "Could not send the sleep request."
            } else if !host.lease_taken(GUARD_ANSWER) {
                "The guard did not confirm the sleep request."
            } else {
                return finish(host, Outcome::Ended, format!("{reason}. Sleep requested."), None);
            };
            (Outcome::Ended, reason, Some(String::from(problem)))
        }
        Err(Stop::LockFailed(e)) => (Outcome::Failed, format!("locking the screen failed: {e}"), None),
        Err(Stop::Restore(line)) => (Outcome::Ended, line.into(), None),
    };
    let cleanup = (!update_lease(None))
        .then(|| "Could not release the session. Check the Mac’s sleep settings.".into());
    finish(host, outcome, line, warnings(warning, cleanup))
}

fn warnings(first: Option<String>, second: Option<String>) -> Option<String> {
    match (first, second) {
        (Some(a), Some(b)) => Some(format!("{a} {b}")),
        (a, b) => a.or(b),
    }
}

/// A safety stop asks the guard to put the Mac to sleep now.
struct Sleep(String);

enum Stop {
    LockFailed(String),
    Restore(&'static str),
}

impl From<Interrupt> for Stop {
    fn from(why: Interrupt) -> Self {
        Self::Restore(match why {
            Interrupt::Signal => "stopped",
            Interrupt::ParentGone => "mcmonad went away",
        })
    }
}

fn keep_awake(host: &impl Host, pace: Pace, session: &Session, initial: &Observation) -> Result<Sleep, Stop> {
    lock_and_confirm(host, pace)?;
    let running = |o: &Observation, warning| {
        Report { warning, holders: host.holders(), ..Report::new(Phase::Running, awake_core::describe(session, o)) }
    };
    let darken = || host.display_off().err().map(|e| format!("turning the display off failed: {e}"));
    let mut last = running(initial, darken());
    host.report(&last);
    let mut ticks: u32 = 0;
    let mut failures: u32 = 0;
    loop {
        host.wait(pace.every)?;
        ticks += 1;
        let o = match observe(host) {
            Ok(o) => {
                failures = 0;
                o
            }
            Err(e) => {
                failures += 1;
                host.log(&format!("observe {e}"));
                if failures > 3 {
                    return Ok(Sleep(format!("{failures} consecutive readings failed")));
                }
                continue;
            }
        };
        // The session's own end comes first: when time is up, the guard is
        // still holding (the lease has LEASE_GRACE to run) and gets asked to
        // sleep, instead of being blamed.
        let (lock, display_off) = match awake_core::tick(session, &o) {
            Tick::End(reason) => return Ok(Sleep(reason.to_string())),
            Tick::Continue { lock, display_off } => (lock, display_off),
        };
        if ticks >= pace.guard_grace {
            match host.sleep_disabled() {
                Ok(true) => {}
                Ok(false) => return Err(Stop::Restore(GUARD_MISSING)),
                Err(e) => {
                    host.log(&format!("checking sleep settings failed: {e}"));
                    return Err(Stop::Restore("could not check sleep settings. Check the Mac before putting it away."));
                }
            }
        }
        let mut warning = None;
        if lock {
            warning = match host.lock() {
                Err(e) => Some(format!("the lid is closed and locking failed: {e}")),
                Ok(()) if ticks > 1 => Some("the screen was unlocked with the lid closed. Requested a lock.".into()),
                Ok(()) => None,
            };
        }
        if display_off {
            warning = warnings(warning, darken());
        }
        let now = running(&o, warning);
        if now != last {
            host.report(&now);
            last = now;
        }
    }
}

/// What `awake check` found: a session's plan (phase `Ready`) or why there
/// would be none (`Refused`, `Failed`), and what it saw of the Mac.
pub struct Check {
    pub report: Report,
    /// The readings, in words; none when the Mac could not be read.
    pub seen: Option<String>,
}

/// Look at the Mac and say what a session of `length` would do now,
/// changing nothing: no lease, no lock, no display change.
pub fn check(host: &impl Host, length: &str, floor: u8) -> Check {
    let answer = |phase, line: String, seen| Check { report: Report::new(phase, line), seen };
    let o = match observe(host) {
        Ok(o) => o,
        Err(e) => return answer(Phase::Failed, format!("could not look at the Mac: {e}"), None),
    };
    let seen = Some(format!(
        "battery {}{}, heat {:?}, lid {}, {}, screen {}",
        o.battery.map_or_else(|| String::from("none"), |b| format!("{b}%")),
        if o.on_ac { " on power" } else { " on battery" },
        o.thermal,
        if o.lid_closed { "closed" } else { "open" },
        match o.displays_on {
            0 => String::from("no display on"),
            1 => String::from("1 display on"),
            n => format!("{n} displays on"),
        },
        if o.locked { "locked" } else { "unlocked" },
    ));
    if let Some(pid) = host.other_session() {
        return answer(Phase::Refused, already_running(pid), seen);
    }
    match awake_core::parse_minutes(length)
        .map_err(|e| e.to_string())
        .and_then(|minutes| awake_core::start(&o, minutes, floor).map_err(|e| e.to_string()))
    {
        Ok(session) => answer(Phase::Ready, awake_core::describe_plan(&session, &o), seen),
        Err(why) => answer(Phase::Refused, why, seen),
    }
}

/// Lock, then wait until macOS says the screen is locked. A session never
/// goes on with a lock that did not take.
fn lock_and_confirm(host: &impl Host, pace: Pace) -> Result<(), Stop> {
    host.lock().map_err(Stop::LockFailed)?;
    let mut reason = "no lock checks scheduled";
    for _ in 0..pace.lock_checks {
        host.wait(pace.lock_settle)?;
        reason = match host.observe() {
            Ok(m) if m.locked => return Ok(()),
            Ok(_) => "macOS still reports the screen unlocked",
            Err(e) => {
                host.log(&format!("checking the lock failed: {e}"));
                "could not confirm the lock. Check the screen before leaving the Mac."
            }
        };
    }
    Err(Stop::LockFailed(reason.into()))
}

fn finish(host: &impl Host, outcome: Outcome, line: String, warning: Option<String>) -> Outcome {
    let (phase, tag) = match outcome {
        Outcome::Ended => (Phase::Ended, "end"),
        Outcome::Refused => (Phase::Refused, "refused"),
        Outcome::Failed => (Phase::Failed, "failed"),
    };
    match &warning {
        Some(w) => host.log(&format!("{tag} {line} ({w})")),
        None => host.log(&format!("{tag} {line}")),
    }
    host.report(&Report { warning, ..Report::new(phase, line) });
    outcome
}

fn already_running(pid: u32) -> String {
    format!("a session is already running (pid {pid}); `awake stop` ends it")
}

fn observe(host: &impl Host) -> Result<Observation, String> {
    let MacState { battery, on_ac, thermal, lid_closed, displays_on, locked } = host.observe()?;
    Ok(Observation { now: host.now(), battery, on_ac, thermal, lid_closed, displays_on, locked })
}

// ---------------------------------------------------------------------------
// The Mac

/// Set from a signal handler or the stdin watcher; read by [`Native::wait`].
static INTERRUPT: AtomicU8 = AtomicU8::new(0);
const BY_SIGNAL: u8 = 1;
const BY_PARENT: u8 = 2;

extern "C" fn on_signal(_: c_int) {
    INTERRUPT.store(BY_SIGNAL, Ordering::SeqCst);
}

/// SIGTERM, SIGINT and SIGHUP end the session cleanly instead of killing it.
pub fn stop_on_signals() {
    for sig in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
        // SAFETY: the handler only stores to an atomic, which is async-signal-safe.
        unsafe { libc::signal(sig, on_signal as *const () as libc::sighandler_t) };
    }
}

/// The session ends when stdin reaches its end: mcmonad holds the other end
/// of the pipe, so it closes when mcmonad exits, however it exits.
pub fn stop_when_stdin_closes() {
    std::thread::spawn(|| {
        let mut sink = [0u8; 256];
        loop {
            // SAFETY: the buffer is valid for its length.
            let n = unsafe { libc::read(0, sink.as_mut_ptr().cast(), sink.len()) };
            if n == 0 || (n < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted) {
                INTERRUPT.store(BY_PARENT, Ordering::SeqCst);
                return;
            }
        }
    });
}

/// How a session's reports are printed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Output {
    /// Words, for a person at a terminal.
    Words,
    /// One [`Report`] JSON line each, for mcmonad.
    Json,
}

pub struct Native {
    pub log: PathBuf,
    pub output: Output,
    /// This program, as the guard sees it.
    pub exe: Option<PathBuf>,
}

impl Native {
    pub fn new(output: Output) -> Self {
        let home = std::env::var_os("HOME").map_or_else(|| PathBuf::from("/tmp"), PathBuf::from);
        Self { log: home.join("Library/Logs/awake.log"), output, exe: this_exe() }
    }
}

impl Host for Native {
    fn now(&self) -> u64 {
        now()
    }
    fn observe(&self) -> Result<MacState, String> {
        let (battery, on_ac) =
            awake_core::parse_battery(&pmset(&["-g", "batt"])?).ok_or("pmset -g batt names no power source")?;
        Ok(MacState {
            battery,
            on_ac,
            lid_closed: read_lid_closed()?,
            thermal: Thermal::from_pressure_level(thermal_pressure_level()?),
            displays_on: displays_on()?,
            locked: screen_locked()?,
        })
    }
    fn lock(&self) -> Result<(), String> {
        lock_screen()
    }
    fn display_off(&self) -> Result<(), String> {
        pmset(&["displaysleepnow"]).map(drop)
    }
    fn lease(&self, lease: Option<Lease>) -> Result<(), String> {
        let path = Path::new(LEASE);
        match lease {
            None => remove_if_exists(path).map_err(|e| format!("{LEASE}: {e}")),
            Some(l) => {
                let dir = path.parent().ok_or("lease has no directory")?;
                std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
                let tmp = dir.join("lease.tmp");
                std::fs::write(&tmp, l.encode()).map_err(|e| format!("{}: {e}", tmp.display()))?;
                std::fs::rename(&tmp, path).map_err(|e| format!("{LEASE}: {e}"))
            }
        }
    }
    fn lease_taken(&self, within: Duration) -> bool {
        wait_for_removal(Path::new(LEASE), within).unwrap_or_else(|e| {
            self.log(&format!("checking the sleep request failed: {e}"));
            false
        })
    }
    fn sleep_disabled(&self) -> Result<bool, String> {
        read_sleep_disabled()
    }
    fn holders(&self) -> Vec<Holder> {
        let text = pmset(&["-g", "assertions"]).unwrap_or_default();
        awake_core::parse_holders(&text).into_iter().filter(|h| h.pid != std::process::id()).collect()
    }
    fn other_session(&self) -> Option<u32> {
        let exe = self.exe.as_deref()?;
        let lease = read_lease()?;
        (lease.pid != std::process::id() && lease.want == Want::Awake && lease.until > now() && runs(lease.pid, exe))
            .then_some(lease.pid)
    }
    fn log(&self, line: &str) {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&self.log) {
            let _ = writeln!(f, "{} pid={} {line}", now(), std::process::id());
        }
    }
    fn wait(&self, d: Duration) -> Result<(), Interrupt> {
        poll_until(d, Duration::from_millis(100), || match INTERRUPT.load(Ordering::SeqCst) {
            BY_SIGNAL => Some(Interrupt::Signal),
            BY_PARENT => Some(Interrupt::ParentGone),
            _ => None,
        })
        .map_or(Ok(()), Err)
    }
    fn report(&self, r: &Report) {
        let mut out = std::io::stdout().lock();
        if writeln!(out, "{}", format_report(self.output, r)).and_then(|()| out.flush()).is_err()
            && self.output == Output::Json
        {
            // Nobody reads the reports any more: mcmonad is gone.
            INTERRUPT.store(BY_PARENT, Ordering::SeqCst);
        }
    }
}

fn wait_for_removal(path: &Path, within: Duration) -> std::io::Result<bool> {
    poll_until(within, Duration::from_millis(200), || match path.try_exists() {
        Ok(true) => None,
        Ok(false) => Some(Ok(true)),
        Err(e) => Some(Err(e)),
    })
    .unwrap_or(Ok(false))
}

fn poll_until<T>(within: Duration, step: Duration, mut ready: impl FnMut() -> Option<T>) -> Option<T> {
    let until = Instant::now() + within;
    loop {
        if let Some(v) = ready() {
            return Some(v);
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        std::thread::sleep(left.min(step));
    }
}

fn format_report(output: Output, r: &Report) -> String {
    if output == Output::Json {
        return r.encode();
    }
    let mut s = match r.phase {
        Phase::Ready => format!("awake: would run: {}", r.line),
        Phase::Running => format!("awake: {}", r.line),
        p => format!("awake: {}: {}", p.as_str(), r.line),
    };
    if let Some(w) = &r.warning {
        s.push_str("\nawake: warning: ");
        s.push_str(w);
    }
    s
}

pub fn pmset(args: &[&str]) -> Result<String, String> {
    run("/usr/bin/pmset", args)
}

pub fn read_sleep_disabled() -> Result<bool, String> {
    awake_core::parse_sleep_disabled(&pmset(&["-g"])?).ok_or_else(|| "pmset -g has no SleepDisabled line".into())
}

pub fn read_lid_closed() -> Result<bool, String> {
    Ok(awake_core::parse_clamshell(&run("/usr/sbin/ioreg", &["-r", "-k", "AppleClamshellState", "-d", "1"])?)
        .unwrap_or(false))
}

pub fn remove_if_exists(path: impl AsRef<Path>) -> std::io::Result<()> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        other => other,
    }
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// The lease, if a well-formed one is there.
pub fn read_lease() -> Option<Lease> {
    std::fs::read_to_string(LEASE).ok().and_then(|t| Lease::decode(&t))
}

/// This program's executable, resolved as `pid_path` resolves others.
pub fn this_exe() -> Option<PathBuf> {
    std::env::current_exe().ok()?.canonicalize().ok()
}

/// `pid` is alive and runs `exe`.
pub fn runs(pid: u32, exe: &Path) -> bool {
    pid_path(pid).as_deref() == Some(exe)
}

pub fn run(program: &str, args: &[&str]) -> Result<String, String> {
    let out = Command::new(program)
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .output()
        .map_err(|e| format!("{program}: {e}"))?;
    if !out.status.success() {
        return Err(format!("{program} {args:?}: {} {}", out.status, String::from_utf8_lossy(&out.stderr).trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// The executable a pid runs, if it is alive.
pub fn pid_path(pid: u32) -> Option<PathBuf> {
    let pid = i32::try_from(pid).ok()?;
    let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: buf is valid for its length, which is what proc_pidpath writes at most.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 {
        return None;
    }
    buf.truncate(n as usize);
    PathBuf::from(String::from_utf8(buf).ok()?).canonicalize().ok()
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGGetOnlineDisplayList(max_displays: u32, online_displays: *mut u32, display_count: *mut u32) -> i32;
    fn CGDisplayIsAsleep(display: u32) -> u32;
    fn CGSessionCopyCurrentDictionary() -> *const c_void;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(alloc: *const c_void, s: *const c_char, encoding: u32) -> *const c_void;
    fn CFDictionaryGetValue(dict: *const c_void, key: *const c_void) -> *const c_void;
    fn CFGetTypeID(cf: *const c_void) -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFBooleanGetValue(b: *const c_void) -> u8;
    fn CFRelease(cf: *const c_void);
}

unsafe extern "C" {
    static kOSThermalNotificationPressureLevelName: *const c_char;
    fn notify_register_check(name: *const c_char, token: *mut c_int) -> u32;
    fn notify_get_state(token: c_int, state: *mut u64) -> u32;
}

const CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

/// How many online displays are not asleep: the built-in one, every attached
/// one and any virtual one (Sidecar, AirPlay) alike. `pmset displaysleepnow`
/// puts them all to sleep together, so a single one still on means the Mac
/// is not dark, whichever of them is the main display.
fn displays_on() -> Result<u32, String> {
    let failed = |doing: &str, code: i32| {
        format!("CoreGraphics could not {doing} the online displays (CGGetOnlineDisplayList error {code}), so awake cannot tell whether every display is dark")
    };
    let mut online: u32 = 0;
    // SAFETY: without an array the call only writes how many displays are online.
    let code = unsafe { CGGetOnlineDisplayList(0, std::ptr::null_mut(), &raw mut online) };
    if code != 0 {
        return Err(failed("count", code));
    }
    if online == 0 {
        return Ok(0);
    }
    let mut ids = vec![0u32; online as usize];
    let mut listed: u32 = 0;
    // SAFETY: `ids` is valid for `online` entries, the most the call writes.
    let code = unsafe { CGGetOnlineDisplayList(online, ids.as_mut_ptr(), &raw mut listed) };
    if code != 0 {
        return Err(failed("list", code));
    }
    // SAFETY: a plain query about each display CoreGraphics has just listed.
    Ok(ids.iter().take(listed as usize).filter(|&&id| unsafe { CGDisplayIsAsleep(id) } == 0).count() as u32)
}

/// `CGSSessionScreenIsLocked` in the login session's dictionary; false when
/// absent. An error when there is no login session to look at.
fn screen_locked() -> Result<bool, String> {
    // SAFETY: a Copy-rule CoreFoundation call; the dictionary is released below.
    let session = unsafe { CGSessionCopyCurrentDictionary() };
    if session.is_null() {
        return Err("no login session (CGSessionCopyCurrentDictionary is empty)".into());
    }
    // SAFETY: the name is a NUL-terminated literal; the string is released below.
    let key = unsafe { CFStringCreateWithCString(std::ptr::null(), c"CGSSessionScreenIsLocked".as_ptr(), CF_STRING_ENCODING_UTF8) };
    let locked = !key.is_null() && {
        // SAFETY: both are live CoreFoundation objects; the value is borrowed (Get rule).
        let value = unsafe { CFDictionaryGetValue(session, key) };
        // SAFETY: the value is checked to be a CFBoolean before it is read as one.
        !value.is_null() && unsafe { CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value) != 0 }
    };
    // SAFETY: each was created or copied above and is released exactly once.
    unsafe {
        if !key.is_null() {
            CFRelease(key);
        }
        CFRelease(session);
    }
    Ok(locked)
}

/// The thermal-pressure level `ProcessInfo.thermalState` is made from.
fn thermal_pressure_level() -> Result<u64, String> {
    static TOKEN: OnceLock<Result<c_int, u32>> = OnceLock::new();
    let token = *TOKEN.get_or_init(|| {
        let mut token: c_int = 0;
        // SAFETY: the name is libSystem's own constant string; the token is written once.
        let status = unsafe { notify_register_check(kOSThermalNotificationPressureLevelName, &raw mut token) };
        if status == 0 { Ok(token) } else { Err(status) }
    });
    let token = token.map_err(|s| format!("notify_register_check failed with status {s}"))?;
    let mut level: u64 = 0;
    // SAFETY: the token was registered above; the level is written once.
    let status = unsafe { notify_get_state(token, &raw mut level) };
    if status == 0 { Ok(level) } else { Err(format!("notify_get_state failed with status {status}")) }
}

/// The Lock Screen that the Apple menu and Ctrl-Cmd-Q use. It locks at once,
/// whatever the "Require password after screen saver" delay, and needs no
/// Accessibility. The function is private to macOS, so it is looked up when
/// called and its absence is an error, never a silent no-op.
fn lock_screen() -> Result<(), String> {
    // SAFETY: the path is a NUL-terminated literal.
    let login = unsafe {
        libc::dlopen(c"/System/Library/PrivateFrameworks/login.framework/Versions/Current/login".as_ptr(), libc::RTLD_LAZY)
    };
    if login.is_null() {
        return Err("macOS has no login.framework to lock with".into());
    }
    // SAFETY: the handle is live and the name is a NUL-terminated literal.
    let symbol = unsafe { libc::dlsym(login, c"SACLockScreenImmediate".as_ptr()) };
    if symbol.is_null() {
        return Err("login.framework has no SACLockScreenImmediate".into());
    }
    // SAFETY: SACLockScreenImmediate is `int (void)`. Its result is not a
    // documented status, so the session checks the lock took instead.
    let lock = unsafe { std::mem::transmute::<*mut c_void, extern "C" fn() -> c_int>(symbol) };
    lock();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    enum LeaseAction {
        Write(Lease),
        Wait(Duration),
        Remove,
    }

    struct Fake {
        mac: Mutex<MacState>,
        /// Applied to `mac` at the given wait.
        script: Mutex<Vec<(u32, MacState)>>,
        waits: Mutex<u32>,
        clock: Mutex<u64>,
        leases: Mutex<Vec<LeaseAction>>,
        reports: Mutex<Vec<Report>>,
        locks: Mutex<u32>,
        darkens: Mutex<u32>,
        guard: Result<bool, &'static str>,
        darken_error: Option<&'static str>,
        guard_takes_sleep: bool,
        lock_result: Result<bool, &'static str>,
        failed_write: Option<Want>,
        remove_fails: bool,
        other: Option<u32>,
        interrupt_at: Option<(u32, Interrupt)>,
        observe_fails_after: Option<(u32, u32)>,
        logs: Mutex<Vec<String>>,
    }

    fn mac() -> MacState {
        MacState {
            battery: Some(80),
            on_ac: false,
            thermal: Thermal::Nominal,
            lid_closed: true,
            displays_on: 0,
            locked: false,
        }
    }

    fn fake() -> Fake {
        Fake {
            mac: Mutex::new(mac()),
            script: Mutex::new(Vec::new()),
            waits: Mutex::new(0),
            clock: Mutex::new(1_000),
            leases: Mutex::new(Vec::new()),
            reports: Mutex::new(Vec::new()),
            locks: Mutex::new(0),
            darkens: Mutex::new(0),
            guard: Ok(true),
            darken_error: None,
            guard_takes_sleep: true,
            lock_result: Ok(true),
            failed_write: None,
            remove_fails: false,
            other: None,
            interrupt_at: None,
            observe_fails_after: None,
            logs: Mutex::new(Vec::new()),
        }
    }

    impl Host for Fake {
        fn now(&self) -> u64 {
            *self.clock.lock().unwrap()
        }
        fn observe(&self) -> Result<MacState, String> {
            if let Some((start, count)) = self.observe_fails_after {
                let w = *self.waits.lock().unwrap();
                if w >= start && w < start + count {
                    return Err("sensor busy".into());
                }
            }
            Ok(*self.mac.lock().unwrap())
        }
        fn lock(&self) -> Result<(), String> {
            *self.locks.lock().unwrap() += 1;
            if self.lock_result? {
                self.mac.lock().unwrap().locked = true;
            }
            Ok(())
        }
        fn display_off(&self) -> Result<(), String> {
            *self.darkens.lock().unwrap() += 1;
            if let Some(e) = self.darken_error { return Err(e.into()); }
            self.mac.lock().unwrap().displays_on = 0;
            Ok(())
        }
        fn lease(&self, lease: Option<Lease>) -> Result<(), String> {
            self.leases.lock().unwrap().push(lease.map_or(LeaseAction::Remove, LeaseAction::Write));
            match lease {
                Some(l) if self.failed_write == Some(l.want) => Err("write denied".into()),
                None if self.remove_fails => Err("remove denied".into()),
                _ => Ok(()),
            }
        }
        fn lease_taken(&self, within: Duration) -> bool {
            self.leases.lock().unwrap().push(LeaseAction::Wait(within));
            self.guard_takes_sleep
        }
        fn sleep_disabled(&self) -> Result<bool, String> {
            self.guard.map_err(String::from)
        }
        fn holders(&self) -> Vec<Holder> {
            Vec::new()
        }
        fn other_session(&self) -> Option<u32> {
            self.other
        }
        fn log(&self, line: &str) {
            self.logs.lock().unwrap().push(line.into());
        }
        fn wait(&self, d: Duration) -> Result<(), Interrupt> {
            let mut w = self.waits.lock().unwrap();
            *w += 1;
            *self.clock.lock().unwrap() += d.as_secs();
            if let Some((at, why)) = self.interrupt_at
                && *w >= at
            {
                return Err(why);
            }
            if let Some((_, m)) = self.script.lock().unwrap().iter().find(|(at, _)| *at == *w) {
                *self.mac.lock().unwrap() = *m;
            }
            Ok(())
        }
        fn report(&self, r: &Report) {
            self.reports.lock().unwrap().push(r.clone());
        }
    }

    impl Fake {
        fn last_report(&self) -> Report {
            self.reports.lock().unwrap().last().cloned().unwrap()
        }
        fn leases(&self) -> Vec<LeaseAction> {
            self.leases.lock().unwrap().clone()
        }
    }

    #[test]
    fn a_low_battery_ends_the_session_and_asks_the_guard_to_sleep() {
        let f = fake();
        f.script.lock().unwrap().push((4, MacState { battery: Some(19), locked: true, ..mac() }));
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_eq!(*f.locks.lock().unwrap(), 1, "locked once at start");
        assert_asked_sleep(&f);
        let r = f.last_report();
        assert_eq!((r.phase, r.line.as_str()), (Phase::Ended, "the battery fell to 19%. Sleep requested."));
        assert_eq!(r.warning, None);
    }

    #[test]
    fn time_up_ends_it_and_sleeps() {
        let f = fake();
        assert_eq!(run_session(&f, NATIVE_PACE, 1, 20), Outcome::Ended);
        assert!(f.last_report().line.starts_with("time is up"));
        assert_asked_sleep(&f);
    }

    #[test]
    fn without_the_guard_the_session_ends_and_says_why() {
        let f = Fake { guard: Ok(false), ..fake() };
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_release_attempt(&f);
        assert!(f.last_report().line.contains("Login Items"));
    }

    #[test]
    fn unavailable_readings_are_not_negative_answers() {
        let f = Fake { guard: Err("pmset unavailable"), ..fake() };
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_release_attempt(&f);
        let line = f.last_report().line;
        assert!(line.contains("check") && !line.contains("Login Items"), "{line}");
        assert!(f.logs.lock().unwrap().iter().any(|entry| entry.contains("pmset unavailable")));

        let g = Fake { observe_fails_after: Some((1, NATIVE_PACE.lock_checks)), ..fake() };
        assert_eq!(run_session(&g, NATIVE_PACE, 30, 20), Outcome::Failed);
        assert_release_attempt(&g);
        assert_eq!(*g.darkens.lock().unwrap(), 0);
        let line = g.last_report().line;
        assert!(line.contains("confirm") && !line.contains("unlocked"), "{line}");
        assert!(g.logs.lock().unwrap().iter().any(|entry| entry.contains("sensor busy")));
    }

    #[test]
    fn a_display_error_keeps_the_lock_warning() {
        let f = Fake { darken_error: Some("display busy"), interrupt_at: Some((4, Interrupt::Signal)), ..fake() };
        f.script.lock().unwrap().push((3, MacState { displays_on: 1, ..mac() }));
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert!(f.reports.lock().unwrap().iter().any(|r| r.phase == Phase::Running &&
            r.warning.as_deref().is_some_and(|w| w.contains("lock") && w.contains("display busy"))));
    }

    #[test]
    fn a_lock_that_does_not_take_starts_nothing() {
        let f = Fake { lock_result: Ok(false), ..fake() };
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Failed);
        assert_release_attempt(&f);
        assert_eq!(*f.waits.lock().unwrap(), NATIVE_PACE.lock_checks);
        assert_eq!(*f.darkens.lock().unwrap(), 0);
        let r = f.last_report();
        assert_eq!(r.phase, Phase::Failed);
        assert!(r.line.contains("unlocked"), "{r:?}");
    }

    #[test]
    fn refuses_below_the_floor_and_beside_another_session() {
        let f = fake();
        *f.mac.lock().unwrap() = MacState { battery: Some(10), ..mac() };
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Refused);
        assert!(f.leases().is_empty(), "nothing written for a refused start");
        let g = Fake { other: Some(4242), ..fake() };
        assert_eq!(run_session(&g, NATIVE_PACE, 30, 20), Outcome::Refused);
        assert!(g.last_report().line.contains("4242"));
        assert_eq!(*g.locks.lock().unwrap(), 0);
    }

    #[test]
    fn a_stop_or_a_vanished_parent_restores_sleep_without_sleeping() {
        for (why, words) in [(Interrupt::Signal, "stopped"), (Interrupt::ParentGone, "mcmonad went away")] {
            let last_check = NATIVE_PACE.lock_checks;
            for at in [1, last_check, last_check + 1, 8] {
                let f = Fake { lock_result: Ok(false), interrupt_at: Some((at, why)), ..fake() };
                f.script.lock().unwrap().push((last_check, MacState { locked: true, ..mac() }));
                assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
                assert_release_attempt(&f);
                assert_eq!(*f.darkens.lock().unwrap(), u32::from(at > last_check));
                assert_eq!(f.last_report().line, words);
                assert_eq!(f.last_report().warning, None);
            }
        }
    }

    #[test]
    fn a_check_plans_or_refuses_in_awake_s_words_and_changes_nothing() {
        let f = fake();
        let c = check(&f, "1h30m", 20);
        assert_eq!((c.report.phase, c.report.line.as_str()), (Phase::Ready, "1:30 · 80% · floor 20%"));
        assert!(c.seen.is_some_and(|s| s.contains("lid closed, no display on")));
        *f.mac.lock().unwrap() = MacState { displays_on: 3, ..mac() };
        assert!(check(&f, "30", 20).seen.is_some_and(|s| s.contains("3 displays on")));
        assert_eq!(*f.darkens.lock().unwrap(), 0, "a check turns no display off");
        let bad = check(&f, "2x", 20);
        assert_eq!(bad.report.phase, Phase::Refused);
        assert!(bad.report.line.contains("not a length of time"), "{:?}", bad.report);
        assert_eq!(check(&f, "13h", 20).report.phase, Phase::Refused, "longer than allowed");
        let busy = Fake { other: Some(4242), ..fake() };
        assert!(check(&busy, "30", 20).report.line.contains("4242"));
        assert!(f.leases().is_empty() && *f.locks.lock().unwrap() == 0, "a check writes no lease and locks nothing");
    }

    #[test]
    fn a_display_that_comes_back_on_under_a_closed_lid_is_turned_off_again() {
        // Any display counts, not only the main one: the count is of them all.
        let f = fake();
        f.script.lock().unwrap().push((4, MacState { displays_on: 1, locked: true, ..mac() }));
        assert_eq!(run_session(&f, NATIVE_PACE, 1, 20), Outcome::Ended);
        assert_eq!(*f.darkens.lock().unwrap(), 2, "at the start, then once for the display that came back");
        let open = fake();
        open.script.lock().unwrap().push((4, MacState { lid_closed: false, displays_on: 3, locked: true, ..mac() }));
        assert_eq!(run_session(&open, NATIVE_PACE, 1, 20), Outcome::Ended);
        assert_eq!(*open.darkens.lock().unwrap(), 1, "with the lid open nothing is forced after the start");
    }

    #[test]
    fn heat_ends_it_even_when_the_guard_grace_period_just_ran_out() {
        let f = Fake { guard: Ok(false), ..fake() };
        let at = 1 + NATIVE_PACE.guard_grace;
        f.script.lock().unwrap().push((at, MacState { thermal: Thermal::Serious, locked: true, ..mac() }));
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_eq!(f.last_report().line, "the Mac got hot (Serious). Sleep requested.");
        assert_asked_sleep(&f);
    }

    fn assert_release_attempt(f: &Fake) {
        use LeaseAction::*;
        let actions = f.leases();
        assert!(matches!(actions.as_slice(), [Write(Lease { want: Want::Awake, .. }), Remove]), "{actions:?}");
    }

    fn assert_asked_sleep(f: &Fake) {
        use LeaseAction::*;
        let actions = f.leases();
        assert!(matches!(actions.as_slice(),
            [Write(Lease { want: Want::Awake, .. }), Write(Lease { want: Want::Sleep, until, .. }), Wait(timeout)]
            if *until > f.now() && *timeout == Duration::from_secs(10)
        ), "{actions:?}");
    }

    #[test]
    fn only_a_successful_lease_write_creates_a_cleanup_obligation() {
        let f = Fake { failed_write: Some(Want::Awake), ..fake() };
        assert_eq!(run_session(&f, NATIVE_PACE, 1, 20), Outcome::Failed);
        assert!(matches!(f.leases().as_slice(), [LeaseAction::Write(Lease { want: Want::Awake, .. })]));
        assert_eq!(*f.locks.lock().unwrap(), 0);
        let denied = Report::new(Phase::Failed, "writing the lease failed: write denied");
        assert_eq!(*f.reports.lock().unwrap(), [denied]);

        let g = Fake { lock_result: Err("lock denied"), remove_fails: true, ..fake() };
        assert_eq!(run_session(&g, NATIVE_PACE, 1, 20), Outcome::Failed);
        assert_release_attempt(&g);
        assert_eq!(*g.darkens.lock().unwrap(), 0);
        let r = g.last_report();
        assert_eq!(r.phase, Phase::Failed);
        assert_eq!(r.line, "locking the screen failed: lock denied");
        assert!(r.warning.as_deref().is_some_and(|s| s.contains("release")), "{r:?}");
        let logs = g.logs.lock().unwrap();
        assert_eq!(logs[1], "lease remove denied");
        assert!(logs[2].starts_with("failed locking the screen failed: lock denied"));
    }

    #[test]
    fn only_a_missing_lease_confirms_removal() {
        let exe = std::env::current_exe().unwrap();
        assert!(!wait_for_removal(&exe, Duration::ZERO).unwrap());
        assert_eq!(wait_for_removal(&exe.join("lease"), Duration::ZERO).unwrap_err().kind(),
                   std::io::ErrorKind::NotADirectory);
        let gone = exe.with_extension(format!("removed-{}", std::process::id()));
        assert!(wait_for_removal(&gone, Duration::ZERO).unwrap());
    }

    #[test]
    fn an_interrupted_session_does_not_claim_normal_sleep_on_cleanup_failure() {
        let f = Fake { interrupt_at: Some((1, Interrupt::Signal)), remove_fails: true, ..fake() };
        assert_eq!(run_session(&f, NATIVE_PACE, 1, 20), Outcome::Ended);
        assert_release_attempt(&f);
        let r = f.last_report();
        assert_eq!(r.line, "stopped");
        assert!(r.warning.as_deref().is_some_and(|s| s.contains("release")), "{r:?}");
    }

    #[test]
    fn a_sleep_request_transfers_cleanup_only_after_acknowledgement() {
        use LeaseAction::*;
        // Start at 1000, confirm after one second and notice expiry at 1061.
        let pid = std::process::id();
        let awake = Write(Lease { pid, until: 1120, want: Want::Awake });
        let sleep = Write(Lease { pid, until: 1121, want: Want::Sleep });
        let wait = Wait(Duration::from_secs(10));
        for (failed_write, guard_takes_sleep, expected, errors) in [
            (None, true, vec![awake, sleep, wait], vec![]),
            (None, false, vec![awake, sleep, wait, Remove], vec!["lease remove denied"]),
            (Some(Want::Sleep), true, vec![awake, sleep, Remove], vec!["lease write denied", "lease remove denied"]),
        ] {
            let f = Fake { failed_write, guard_takes_sleep, remove_fails: true, ..fake() };
            assert_eq!(run_session(&f, NATIVE_PACE, 1, 20), Outcome::Ended);
            assert_eq!(f.leases(), expected);
            let logs = f.logs.lock().unwrap();
            assert_eq!(&logs[1..logs.len() - 1], errors);
            let r = f.last_report();
            assert_eq!(r.phase, Phase::Ended);
            if failed_write.is_none() && guard_takes_sleep {
                assert_eq!(r.line, "time is up. Sleep requested.");
                assert_eq!(r.warning, None);
            } else {
                assert_eq!(r.line, "time is up");
                let warning = r.warning.unwrap();
                assert!(warning.contains("release"), "{warning}");
                assert!(warning.contains(if failed_write.is_some() { "send" } else { "confirm" }), "{warning}");
            }
        }
    }

    #[test]
    fn a_sleep_request_the_guard_never_takes_is_taken_back_and_said() {
        let f = Fake { guard_takes_sleep: false, ..fake() };
        f.script.lock().unwrap().push((3, MacState { thermal: Thermal::Critical, locked: true, ..mac() }));
        assert_eq!(run_session(&f, NATIVE_PACE, 30, 20), Outcome::Ended);
        let r = f.last_report();
        assert!(!r.line.contains("goes to sleep"));
        assert!(!r.warning.as_deref().unwrap().contains("release"));
        assert!(r.warning.as_deref().is_some_and(|w| w.contains("confirm")), "{r:?}");
        assert_eq!(f.leases().last(), Some(&LeaseAction::Remove), "the session removed its own request");
        assert!(f.logs.lock().unwrap().last().is_some_and(|l| l.starts_with("end ") && l.contains("confirm")));
    }

    #[test]
    fn observe_failures_and_word_formatting_preserve_contract() {
        // check fails cleanly when observe fails.
        let broken = Fake { observe_fails_after: Some((0, 1)), ..fake() };
        let c = check(&broken, "30", 20);
        assert_eq!(c.report.phase, Phase::Failed);
        assert_eq!(c.seen, None);

        // Transient observe errors (< 4 in a row) do not end the session; 4 in a row do.
        let transient = Fake { observe_fails_after: Some((2, 3)), ..fake() };
        assert_eq!(run_session(&transient, NATIVE_PACE, 1, 20), Outcome::Ended);
        assert!(transient.last_report().line.starts_with("time is up"));

        let persistent = Fake { observe_fails_after: Some((2, 10)), ..fake() };
        assert_eq!(run_session(&persistent, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_eq!(persistent.last_report().line, "4 consecutive readings failed. Sleep requested.");
        assert_eq!(persistent.logs.lock().unwrap().iter().filter(|l| *l == "observe sensor busy").count(), 4);
        assert_asked_sleep(&persistent);

        // Interrupt during lock confirmation takes back the lease without sleeping.
        let interrupted = Fake { lock_result: Ok(false), interrupt_at: Some((1, Interrupt::Signal)), ..fake() };
        assert_eq!(run_session(&interrupted, NATIVE_PACE, 30, 20), Outcome::Ended);
        assert_release_attempt(&interrupted);
        assert!(interrupted.last_report().line.starts_with("stopped"));

        // Report formatting covers all phases and warnings.
        for (phase, expected) in [
            (Phase::Ready, "awake: would run: x"),
            (Phase::Running, "awake: x"),
            (Phase::Ended, "awake: ended: x"),
            (Phase::Refused, "awake: refused: x"),
            (Phase::Failed, "awake: failed: x"),
        ] {
            assert_eq!(format_report(Output::Words, &Report::new(phase, "x")), expected);
        }
        let warned = Report { warning: Some("warn".into()), ..Report::new(Phase::Ended, "done") };
        assert_eq!(format_report(Output::Words, &warned), "awake: ended: done\nawake: warning: warn");
        assert_eq!(format_report(Output::Json, &warned), warned.encode());

        // poll_until returns immediately on hit and None on zero deadline miss.
        assert_eq!(poll_until(Duration::from_secs(1), Duration::from_millis(10), || Some(7)), Some(7));
        assert_eq!(poll_until(Duration::ZERO, Duration::from_millis(10), || Option::<u8>::None), None);
    }
}
