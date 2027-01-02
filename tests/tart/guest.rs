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

pub struct Guest<'a> {
    name: String,
    pub upgrade: Option<Upgrade<'a>>,
}

#[derive(Clone, Copy)]
pub struct Transfer<'a> {
    directory: &'a str,
    name: &'a str,
}

impl<'a> Transfer<'a> {
    fn file(source: &'a str) -> Run<Self> {
        let path = Path::new(source);
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|_| path.is_file())
            .ok_or(Failure::Setup("Supply a regular file for the guest package or activation tool."))?;
        let directory = path.parent().and_then(Path::to_str).filter(|p| !p.is_empty()).unwrap_or(".");
        Ok(Self { directory, name })
    }

    // Follow a Nix result link. Understudy passes the final arguments to
    // tar, so select only this one literal filename.
    fn send(self, guest: &Guest, destination: &str) -> Run<()> {
        run(
            "Copying the selected file to the guest",
            "180",
            &[
                "understudy",
                "vm",
                "push",
                &guest.name,
                self.directory,
                destination,
                "-h",
                "--no-recursion",
                &format!("./{}", self.name),
            ],
            None,
        )
        .map(drop)
    }
}

#[derive(Clone, Copy)]
pub enum Upgrade<'a> {
    Finder(&'a str),
    Package(Transfer<'a>),
    Home { apps: &'a str, tool: Transfer<'a> },
}

impl<'a> Upgrade<'a> {
    pub fn read(source: &'a str, tool: Option<&'a str>) -> Run<Self> {
        if source.ends_with(".pkg") && tool.is_none() {
            return Ok(Self::Package(Transfer::file(source)?));
        }
        require_pair(source)?;
        Ok(match tool {
            Some(tool) => Self::Home { apps: source, tool: Transfer::file(tool)? },
            None => Self::Finder(source),
        })
    }
}

fn installer<'a>(uid: &str, package: &'a str) -> Run<Vec<&'a str>> {
    let uid = uid.parse::<u32>().map_err(|_| Failure::Setup("Expected the guest agent's numeric UID."))?;
    let mut args = if uid == 0 { vec![] } else { vec!["/usr/bin/sudo", "-n"] };
    args.extend(["/usr/sbin/installer", "-pkg", package, "-target", "/"]);
    Ok(args)
}

impl Guest<'_> {
    fn applications(&self) -> &'static str {
        match self.upgrade {
            Some(Upgrade::Home { .. }) => "/Users/admin/Applications",
            _ => "/Applications",
        }
    }

    pub fn path(&self, relative: &str) -> String {
        format!("{}/{relative}", self.applications())
    }

    pub fn pattern(&self, executable: &str) -> String {
        self.path(executable).replace('.', "[.]")
    }

    pub fn exec(&self, op: &'static str, argv: &[&str]) -> Run<String> {
        run(op, "12", &[&["tart", "exec", &self.name][..], argv].concat(), None)
    }

    pub fn while_paused(&self, process: &str, check: impl FnOnce() -> Run<()>) -> Run<()> {
        let signal = |op, how| self.exec(op, &["pkill", how, "-x", "-f", &self.pattern(process)]).map(drop);
        signal("Pausing the guest process", "-STOP")?;
        finish(check(), signal("Resuming the guest process", "-CONT"))
    }

    // Give nc one second to disconnect before allowing a decision. The
    // brain rejects requests older than two seconds. A slow guest must
    // still prove that the move happened by observing the actual windows.
    pub fn disconnect(&self, args: &[&str]) -> Run<()> {
        const SOCKET: &str = "/Users/admin/.config/mcmonad/query.sock";
        let encode = ["jq", "-cn", "--args", "$ARGS.positional", "--", "v1"];
        let mut request = run("Encoding the interrupted request", "4", &[&encode[..], args].concat(), None)?;
        request.push('\n');
        self.while_paused(crate::BRAIN, || {
            let reply = run(
                "Disconnecting before the brain can answer",
                "6",
                &["tart", "exec", "-i", &self.name, "/usr/bin/nc", "-U", "-w", "1", SOCKET],
                Some(request.as_bytes()),
            )?;
            if !reply.is_empty() {
                return Err(Failure::Setup("The interrupted request unexpectedly received an answer."));
            }
            Ok(())
        })
    }

    // Transfer only the application. All terminal state belongs to the guest.
    pub fn install_ghostty(&self) -> Run<()> {
        run(
            "Copying Ghostty into the guest",
            "90",
            &["understudy", "vm", "push", &self.name, "/Applications", "/Applications", "Ghostty.app"],
            None,
        )?;
        self.exec(
            "Verifying Ghostty",
            &["codesign", "--verify", "--deep", "--strict", "/Applications/Ghostty.app"],
        )?;
        Ok(())
    }

    pub fn compile(&self) -> Run<()> {
        run(
            "Compiling a guest configuration with the shipped compiler",
            "75",
            &["tart", "exec", &self.name, &self.path(crate::BRAIN), "--recompile"],
            None,
        )
        .map(drop)
    }

    pub fn configuration(&self, source: &str) -> Run<()> {
        let written = run(
            "Writing the disposable guest configuration",
            "12",
            &["tart", "exec", "-i", &self.name, "tee", "/Users/admin/.config/mcmonad/mcmonad.hs"],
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
        run_expecting(op, "12", &[&["tart", "exec", &self.name][..], argv].concat(), None, 1)
    }

    // System Events is already available to osascript via Understudy's SSH
    // session. No new automation grant for the guest agent is necessary.
    pub fn ui(&self, request: &str) -> Run<String> {
        self.ui_step("Reading or operating the guest UI", request)
    }

    pub fn ui_step(&self, op: &'static str, request: &str) -> Run<String> {
        if request.contains('\'') {
            return Err(Failure::Setup("Unexpected quote in a fixture UI request."));
        }
        run(
            op,
            "12",
            &[
                "understudy",
                "vm",
                "ssh",
                &self.name,
                "/usr/bin/osascript",
                "-e",
                &format!("'tell application \"System Events\" to {request}'"),
            ],
            None,
        )
    }

    pub fn click(&self, x: u16, y: u16) -> Run<()> {
        run(
            "Posting a physical click to the disposable guest",
            "12",
            &["understudy", "vm", "click", &self.name, &x.to_string(), &y.to_string()],
            None,
        )
        .map(drop)
    }

    pub fn type_into_sheet(&self, bytes: &[u8]) -> Run<()> {
        run(
            "Entering the synthetic guest credential",
            "12",
            &["understudy", "vm", "type", &self.name, "-"],
            Some(bytes),
        )
        .map(drop)
    }

    fn boot(&self, interactive: bool) -> Run<Child> {
        run(
            "Setting the VM display",
            "30",
            // A point hint can restore the base image's 1024x768 HiDPI mode.
            &["tart", "set", &self.name, "--display", "1920x1080px", "--no-display-refit"],
            None,
        )?;
        let mut tart = Command::new("tart");
        tart.args(["run", "--no-clipboard", "--no-audio"]);
        if !interactive {
            tart.arg("--no-graphics");
        }
        tart.arg(&self.name)
            .env("TART_NO_AUTO_PRUNE", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| Failure::Io("Booting the Tart clone", e))
    }

    fn install(&self, apps: &str) -> Run<()> {
        run("Waiting for the guest network", "100", &["tart", "ip", "--wait", "90", &self.name], None)?;
        wait("the guest desktop", 90, || {
            self.exec("Looking for Finder", &["pgrep", "-x", "Finder"])?;
            Ok(None)
        })?;
        // Tart reports the requested resolution. Check what AppKit will
        // actually give the tiler before attributing any mismatch to it.
        wait("a 1920x1080 point guest desktop", 10, || {
            let frame = self.exec("Reading the guest display size", &[
                "/usr/bin/osascript", "-l", "JavaScript", "-e",
                r#"ObjC.import("AppKit"); const size = $.NSScreen.mainScreen.frame.size; size.width + "x" + size.height"#,
            ])?;
            let dimension = |s: &str| s.parse::<u32>().ok().filter(|n| *n > 0);
            let (width, height) = frame.split_once('x')
                .and_then(|(w, h)| Some((dimension(w)?, dimension(h)?)))
                .ok_or(Failure::Setup("AppKit did not report two positive guest display dimensions."))?;
            Ok(((width, height) != (1920, 1080)).then(|| format!("AppKit reported {width}x{height}")))
        })?;
        if let Some(Upgrade::Home { tool, .. }) = self.upgrade {
            if self.exec("Identifying the guest login", &["id", "-un"])? != "admin" {
                return Err(Failure::Setup("Home activation needs the disposable admin login."));
            }
            tool.send(self, "/tmp/mcmonad-tool")?;
            self.push(apps, "/tmp/mcmonad-initial")?;
            self.activate(tool, "/tmp/mcmonad-initial", 0)?;
            eprintln!("PASS the activation tool installed both old apps under the guest home");
        } else {
            self.push(apps, self.applications())?;
        }
        self.verify()
    }

    fn push(&self, apps: &str, destination: &'static str) -> Run<()> {
        // Tar preserves the relative symlinks in the Nix-built bundle.
        run(
            "Installing both app bundles",
            "180",
            &["understudy", "vm", "push", &self.name, apps, destination, "MCMonad.app", "MCMonadCore.app"],
            None,
        )
        .map(drop)
    }

    fn verify(&self) -> Run<()> {
        self.exec(
            "Verifying the Swift app",
            &["codesign", "--verify", "--deep", "--strict", &self.path("MCMonadCore.app")],
        )?;
        self.exec(
            "Verifying the Haskell executable",
            &["codesign", "--verify", "--strict", &self.path(crate::BRAIN)],
        )?;
        Ok(())
    }

    fn different_core(&self, other: &str) -> Run<()> {
        match self.exec("Comparing the two Swift executables", &["cmp", "-s", &self.path(crate::CORE), other])
        {
            Err(Failure::Tool(_, status)) if status.code() == Some(1) => Ok(()),
            Err(e) => Err(e),
            Ok(_) => Err(Failure::Setup(
                "The Swift executables are identical. Use distinct builds to test Accessibility retention.",
            )),
        }
    }

    // Stage the entire transfer before disturbing either live bundle.
    pub fn stage_upgrade(&self, upgrade: Upgrade) -> Run<()> {
        match upgrade {
            Upgrade::Finder(apps) | Upgrade::Home { apps, .. } => {
                self.push(apps, "/tmp/mcmonad-new")?;
                self.different_core("/tmp/mcmonad-new/MCMonadCore.app/Contents/MacOS/mcmonad-core")
            }
            Upgrade::Package(package) => {
                package.send(self, "/tmp/mcmonad-new")?;
                self.exec(
                    "Saving the original guest core",
                    &["cp", &self.path(crate::CORE), "/tmp/mcmonad-old-core"],
                )?;
                Ok(())
            }
        }
    }

    // Use the signed pair unchanged. The disposable guest has no local signing key.
    pub fn activate(&self, tool: Transfer, source: &str, expected: i32) -> Run<()> {
        let installer = format!("/tmp/mcmonad-tool/{}", tool.name);
        let build = self.exec(
            "Reading the guest generation",
            &["cat", &format!("{source}/MCMonad.app/Contents/Resources/mcmonad-build")],
        )?;
        for (verb, status) in [("check", 0), ("fail", expected)] {
            run_expecting(
                if verb == "check" { "Verifying activation inputs" } else { "Activating the guest pair" },
                "180",
                &[
                    "tart",
                    "exec",
                    &self.name,
                    "/usr/bin/env",
                    "HOME=/Users/admin",
                    &installer,
                    verb,
                    source,
                    "",
                    &build,
                ],
                None,
                status,
            )?;
        }
        Ok(())
    }

    pub fn replace_pair(&self, upgrade: Upgrade) -> Run<()> {
        if let Upgrade::Home { tool, .. } = upgrade {
            self.activate(tool, "/tmp/mcmonad-new", 0)?;
            return self.verify();
        }
        if let Upgrade::Package(Transfer { name, .. }) = upgrade {
            let uid = self.exec("Identifying the guest agent user", &["/usr/bin/id", "-u"])?;
            let package = format!("/tmp/mcmonad-new/{name}");
            let args = installer(&uid, &package)?;
            run(
                "Installing the package on the disposable guest",
                "180",
                &[&["tart", "exec", &self.name][..], &args].concat(),
                None,
            )?;
            self.verify()?;
            return self.different_core("/tmp/mcmonad-old-core");
        }
        self.exec("Reserving space for the old bundles", &["mkdir", "/tmp/mcmonad-old"])?;
        self.exec(
            "Moving both live bundles aside",
            &["mv", "/Applications/MCMonad.app", "/Applications/MCMonadCore.app", "/tmp/mcmonad-old"],
        )?;
        self.exec(
            "Installing the new pair at the same paths",
            &["mv", "/tmp/mcmonad-new/MCMonad.app", "/tmp/mcmonad-new/MCMonadCore.app", "/Applications"],
        )?;
        self.verify()
    }

    fn stop(&self, child: &mut Child) -> Run<()> {
        let io = |e| Failure::Io("Waiting for the Tart VM process", e);
        if let Some(status) = child.try_wait().map_err(io)? {
            return Err(Failure::Tool("Tart exited before test teardown", status));
        }
        run("Stopping the Tart clone", "35", &["tart", "stop", &self.name, "--timeout", "20"], None)?;
        wait("Tart to release its clone", 5, || match child.try_wait().map_err(io)? {
            None => Ok(Some("Tart was still running".into())),
            Some(status) if status.success() => Ok(None),
            Some(status) => Err(Failure::Tool("Tart shutdown", status)),
        })
    }
}

#[test]
fn installer_is_noninteractive_and_targets_only_the_guest_root() {
    let package = "/tmp/mcmonad-new/test release.pkg";
    let direct = ["/usr/sbin/installer", "-pkg", package, "-target", "/"];
    assert_eq!(installer("0", package).unwrap(), direct);
    assert_eq!(installer("501", package).unwrap(), [&["/usr/bin/sudo", "-n"][..], &direct].concat());
    assert!(installer("", package).is_err());
    assert!(installer("0\n501", package).is_err());
}

fn require_pair(apps: &str) -> Run<()> {
    for app in ["MCMonad.app", "MCMonadCore.app"] {
        if !Path::new(apps).join(app).is_dir() {
            return Err(Failure::Setup("Supply the Applications directory containing both McMonad bundles."));
        }
    }
    Ok(())
}

pub fn with_clone(
    apps: &str,
    upgrade: Option<Upgrade>,
    interactive: bool,
    test: impl FnOnce(&Guest) -> Run<()>,
) -> Run<()> {
    require_pair(apps)?;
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
    let guest = Guest { name, upgrade };
    let outcome = guest.boot(interactive).and_then(|mut child| {
        let result = guest.install(apps).and_then(|_| test(&guest));
        finish(result, guest.stop(&mut child))
    });
    let cleanup =
        run("Deleting the disposable Tart VM", "45", &["tart", "delete", &guest.name], None).map(drop);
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
