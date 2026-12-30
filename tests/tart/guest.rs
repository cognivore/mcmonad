//! Only a successful local clone creates a Guest. Never accept a VM name
//! from the caller. In particular, Understudy's "fresh" deletes a namesake.

use std::io::{self, Read, Write};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};
use std::{fmt, path::Path, thread};

pub type Run<T> = Result<T, Failure>;

#[derive(Debug)]
pub enum Failure {
    Setup(&'static str),
    Io(&'static str, io::Error),
    Tool(&'static str, ExitStatus),
    Wait(&'static str, String),
    Both(Box<Failure>, Box<Failure>),
}

impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Setup(reason) => f.write_str(reason),
            Self::Io(op, cause) => write!(f, "{op} failed. {cause}"),
            Self::Tool(op, status) => write!(f, "{op} failed with {status}. Guest output withheld."),
            Self::Wait(goal, last) => write!(f, "Timed out waiting for {goal}. Last observation was {last}."),
            Self::Both(primary, cleanup) => write!(f, "{primary} Cleanup also failed. {cleanup}"),
        }
    }
}

fn finish(primary: Run<()>, cleanup: Run<()>) -> Run<()> {
    match (primary, cleanup) {
        (Err(p), Err(c)) => Err(Failure::Both(Box::new(p), Box::new(c))),
        (Err(e), _) | (_, Err(e)) => Err(e),
        _ => Ok(()),
    }
}

// No arbitrary stderr, AX text or command arguments in failure records.
// The only captured replies are small values from the fixture's own probes.
pub(super) fn run(op: &'static str, seconds: &str, args: &[&str], input: Option<&[u8]>) -> Run<String> {
    run_expecting(op, seconds, args, input, 0)
}

fn run_expecting(
    op: &'static str,
    seconds: &str,
    args: &[&str],
    input: Option<&[u8]>,
    expected: i32,
) -> Run<String> {
    let io = |e| Failure::Io(op, e);
    let mut child = Command::new("timeout")
        .args(["-k", "5", seconds])
        .args(args)
        .env("TART_NO_AUTO_PRUNE", "1")
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(io)?;
    let sent = match (child.stdin.take(), input) {
        (Some(mut pipe), Some(bytes)) => pipe.write_all(bytes),
        _ => Ok(()),
    };
    let mut bytes = Vec::new();
    let received = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("A piped response was required to observe the guest."))
        .and_then(|pipe| pipe.take(8193).read_to_end(&mut bytes));
    let status = child.wait().map_err(io)?;
    if status.success() && expected != 0 {
        return Err(Failure::Setup("The guest accepted a request that should have been rejected."));
    }
    if status.code() != Some(expected) {
        return Err(Failure::Tool(op, status));
    }
    sent.map_err(io)?;
    received.map_err(io)?;
    if bytes.len() > 8192 {
        return Err(Failure::Setup("Unexpectedly large Tart or guest response."));
    }
    let output = String::from_utf8(bytes).map_err(|_| Failure::Setup("The probe returned invalid UTF-8."))?;
    Ok(output.trim().to_owned())
}

pub fn wait(goal: &'static str, seconds: u64, mut probe: impl FnMut() -> Run<Option<String>>) -> Run<()> {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    loop {
        let last = match probe() {
            Ok(None) => return Ok(()),
            Ok(Some(last)) => last,
            // Only observation calls enter wait. Retry missing elements (1)
            // and timed-out reads (124) while the guest agent comes up.
            Err(e @ Failure::Tool(_, status)) if matches!(status.code(), Some(1 | 124)) => e.to_string(),
            Err(e) => return Err(e),
        };
        if Instant::now() >= deadline {
            return Err(Failure::Wait(goal, last));
        }
        thread::sleep(Duration::from_millis(400));
    }
}

pub struct Guest(String);

impl Guest {
    pub fn exec(&self, op: &'static str, argv: &[&str]) -> Run<String> {
        run(op, "12", &[&["tart", "exec", &self.0][..], argv].concat(), None)
    }

    pub fn compile(&self) -> Run<()> {
        run(
            "Compiling a guest configuration with the shipped compiler",
            "75",
            &["tart", "exec", &self.0, "/Applications/MCMonad.app/Contents/MacOS/mcmonad", "--recompile"],
            None,
        )
        .map(drop)
    }

    pub fn configuration(&self, source: &str) -> Run<()> {
        let written = run(
            "Writing the disposable guest configuration",
            "12",
            &["tart", "exec", "-i", &self.0, "tee", "/Users/admin/.config/mcmonad/mcmonad.hs"],
            Some(source.as_bytes()),
        )?;
        if written != source.trim() {
            return Err(Failure::Setup("The test configuration did not reach the guest unchanged."));
        }
        Ok(())
    }

    /// A refusal must exit 1 and return a protocol error. Keep its stdout
    /// for the caller so a transport failure cannot count as a refusal.
    pub fn rejected(&self, op: &'static str, argv: &[&str]) -> Run<String> {
        run_expecting(op, "12", &[&["tart", "exec", &self.0][..], argv].concat(), None, 1)
    }

    // System Events is already available to osascript via Understudy's SSH
    // session. No new automation grant for the guest agent is necessary.
    pub fn ui(&self, request: &str) -> Run<String> {
        if request.contains('\'') {
            return Err(Failure::Setup("Unexpected quote in a fixture UI request."));
        }
        run(
            "Reading or operating the guest UI",
            "12",
            &[
                "understudy",
                "vm",
                "ssh",
                &self.0,
                "/usr/bin/osascript",
                "-e",
                &format!("'tell application \"System Events\" to {request}'"),
            ],
            None,
        )
    }

    pub fn type_into_sheet(&self, bytes: &[u8]) -> Run<()> {
        run(
            "Entering the synthetic guest credential",
            "12",
            &["understudy", "vm", "type", &self.0, "-"],
            Some(bytes),
        )
        .map(drop)
    }

    fn boot(&self, interactive: bool) -> Run<Child> {
        run(
            "Setting the VM display",
            "30",
            &["tart", "set", &self.0, "--display", "1920x1080pt", "--no-display-refit"],
            None,
        )?;
        let mut tart = Command::new("tart");
        tart.args(["run", "--no-clipboard", "--no-audio"]);
        if !interactive {
            tart.arg("--no-graphics");
        }
        tart.arg(&self.0)
            .env("TART_NO_AUTO_PRUNE", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| Failure::Io("Booting the Tart clone", e))
    }

    fn install(&self, apps: &str) -> Run<()> {
        run("Waiting for the guest network", "100", &["tart", "ip", "--wait", "90", &self.0], None)?;
        wait("the guest desktop", 90, || {
            self.exec("Looking for Finder", &["pgrep", "-x", "Finder"])?;
            Ok(None)
        })?;
        // Tar preserves the relative symlinks in the Nix-built bundle.
        run(
            "Installing both app bundles",
            "180",
            &["understudy", "vm", "push", &self.0, apps, "/Applications", "MCMonad.app", "MCMonadCore.app"],
            None,
        )?;
        self.exec(
            "Verifying the Swift app",
            &["codesign", "--verify", "--deep", "--strict", "/Applications/MCMonadCore.app"],
        )?;
        self.exec(
            "Verifying the Haskell executable",
            &["codesign", "--verify", "--strict", "/Applications/MCMonad.app/Contents/MacOS/mcmonad"],
        )?;
        Ok(())
    }

    fn stop(&self, child: &mut Child) -> Run<()> {
        let io = |e| Failure::Io("Waiting for the Tart VM process", e);
        if let Some(status) = child.try_wait().map_err(io)? {
            return Err(Failure::Tool("Tart exited before test teardown", status));
        }
        run("Stopping the Tart clone", "35", &["tart", "stop", &self.0, "--timeout", "20"], None)?;
        wait("Tart to release its clone", 5, || match child.try_wait().map_err(io)? {
            None => Ok(Some("Tart was still running".into())),
            Some(status) if status.success() => Ok(None),
            Some(status) => Err(Failure::Tool("Tart shutdown", status)),
        })
    }
}

pub fn with_clone(apps: &str, interactive: bool, test: impl FnOnce(&Guest) -> Run<()>) -> Run<()> {
    for app in ["MCMonad.app", "MCMonadCore.app"] {
        if !Path::new(apps).join(app).is_dir() {
            return Err(Failure::Setup("Supply the Applications directory containing both McMonad bundles."));
        }
    }
    let name = format!("mcmonad-{}", run("Naming the clone", "5", &["uuidgen"], None)?);
    let names =
        run("Listing local Tart images", "20", &["tart", "list", "--quiet", "--source", "local"], None)?;
    if !names.lines().any(|n| n == "understudy-base") || names.lines().any(|n| n == name) {
        return Err(Failure::Setup(
            "A local understudy-base and an unused clone name are required. No VM was changed.",
        ));
    }
    eprintln!("Cloning understudy-base as {name}");
    run("Creating the disposable Tart VM", "60", &["tart", "clone", "understudy-base", &name], None)?;
    let guest = Guest(name);
    let outcome = guest.boot(interactive).and_then(|mut child| {
        let result = guest.install(apps).and_then(|_| test(&guest));
        finish(result, guest.stop(&mut child))
    });
    let cleanup = run("Deleting the disposable Tart VM", "45", &["tart", "delete", &guest.0], None).map(drop);
    finish(outcome, cleanup)
}

#[test]
fn cleanup_cannot_hide_a_failed_check() {
    let primary = || Failure::Setup("The tile was missing.");
    let cleanup = || Failure::Setup("The clone could not be removed.");
    assert!(matches!(finish(Err(primary()), Err(cleanup())), Err(Failure::Both(_, _))));
    assert!(matches!(finish(Ok(()), Err(cleanup())), Err(Failure::Setup("The clone could not be removed."))));
    assert!(matches!(finish(Err(primary()), Ok(())), Err(Failure::Setup("The tile was missing."))));
}
