//! Replace live apps without stopping it or touching the
//! Accessibility pane again. A process can keep its argv after a rename.

use crate::guest::{wait, Failure, Guest, Run, Upgrade};
use crate::{app_pid, handshakes, login_job, login_target, BRAIN, CORE};
use std::num::NonZeroU32;

fn supervisor(details: &str) -> Run<NonZeroU32> {
    let mut pids = details.lines().filter_map(|line| line.trim().strip_prefix("pid = "));
    match (pids.next().and_then(|s| s.parse().ok()), pids.next()) {
        (Some(pid), None) => Ok(pid),
        _ => Err(Failure::Setup("Expected one positive supervisor PID in the running launchd job.")),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Processes {
    supervisor: NonZeroU32,
    core: NonZeroU32,
    brain: NonZeroU32,
}

impl Processes {
    fn installed(guest: &Guest) -> Run<Self> {
        let active = Self {
            supervisor: supervisor(&login_job(guest)?)?,
            core: app_pid(guest, CORE)?,
            brain: app_pid(guest, BRAIN)?,
        };
        // Match the mapped executable by file identity. A stale process
        // with the same path in its command line cannot satisfy this.
        for (pid, file) in [
            (active.supervisor, "MCMonad.app/Contents/MacOS/mcmonad-launcher"),
            (active.core, CORE),
            (active.brain, BRAIN),
        ] {
            guest.exec(
                "Checking the process maps the installed executable",
                &[
                    "/usr/sbin/lsof",
                    "-nP",
                    "-a",
                    "-p",
                    &pid.to_string(),
                    "-d",
                    "txt",
                    "-t",
                    "--",
                    &guest.path(file),
                ],
            )?;
        }
        Ok(active)
    }

    fn replaced(self, old: Self) -> Run<()> {
        if self.supervisor == old.supervisor {
            return Err(Failure::Setup("The launchd job still runs the previous supervisor."));
        }
        if self.core == old.core {
            return Err(Failure::Setup("The old Swift core survived the upgrade."));
        }
        if self.brain == old.brain {
            return Err(Failure::Setup("The old Haskell brain survived the upgrade."));
        }
        Ok(())
    }

    fn survived_reopen(self, current: Self, before: u32, after: u32) -> Run<()> {
        if current != self {
            return Err(Failure::Setup("Reactivating or reopening McMonad replaced a running process."));
        }
        if after.checked_sub(before) != Some(1) {
            return Err(Failure::Setup(
                "An upgrade must add exactly one handshake, even after reactivation or reopen.",
            ));
        }
        Ok(())
    }
}

// Simulate losing the supervisor before it can signal its sibling. The
// launchd job is selected by label and only inside the disposable guest.
fn lose_supervisor(guest: &Guest, old: Processes) -> Run<()> {
    let started = handshakes(guest)?;
    let job = login_target(guest)?;
    guest.exec("Stopping just the guest supervisor", &["launchctl", "kill", "SIGKILL", &job])?;
    wait("the core to notice its supervisor exiting", 15, || {
        guest.exec(
            "Checking the core retired itself",
            &[
                "grep",
                "-Fq",
                "The launcher exited. Restoring parked windows",
                "/Users/admin/Library/Logs/mcmonad-core.log",
            ],
        )?;
        Ok(None)
    })?;
    wait("the new launchd job and its children to reconnect", 30, || {
        Ok((handshakes(guest)? <= started).then(|| "no replacement handshake".into()))
    })?;
    Processes::installed(guest)?.replaced(old)?;
    eprintln!("PASS a lost supervisor retired its own core and launchd restored the pair");
    Ok(())
}

pub fn exercise(guest: &Guest, upgrade: Upgrade) -> Run<()> {
    guest.stage_upgrade(upgrade)?;
    let old = Processes::installed(guest)?;
    let started = handshakes(guest)?;
    // Unmarked installations predate automatic replacement detection.
    // Reopening the app is the migration path for those versions only.
    let watches = match guest.exec(
        "Checking whether the old launcher supports live upgrades",
        &["test", "-f", &guest.path("MCMonad.app/Contents/Resources/mcmonad-build")],
    ) {
        Ok(_) => true,
        Err(Failure::Tool(_, status)) if status.code() == Some(1) => false,
        Err(e) => return Err(e),
    };
    if let Upgrade::Home { tool, .. } = upgrade {
        let config = "/Users/admin/.config/mcmonad/mcmonad.hs";
        guest.exec("Checking the edit belongs to this test", &["test", "!", "-e", config])?;
        guest.configuration("main = syntheticActivationFailure\n")?;
        guest.activate(tool, "/tmp/mcmonad-new", 1)?;
        guest.exec(
            "Verifying the expected GHC error",
            &["grep", "-q", "syntheticActivationFailure", "/Users/admin/.config/mcmonad/recompile.log"],
        )?;
        if Processes::installed(guest)? != old || handshakes(guest)? != started {
            return Err(Failure::Setup("A rejected activation displaced running guest processes."));
        }
        eprintln!("PASS failed activation restored the mapped pair without restarting");
        guest.exec("Retiring the disposable invalid edit", &["mv", config, "/tmp/mcmonad-invalid.hs"])?;
    }
    guest.replace_pair(upgrade)?;
    if !watches {
        guest.exec("Reopening the replacement through Finder", &["open", &guest.path("MCMonad.app")])?;
    }
    wait("the upgraded pair to connect with the original Accessibility grant", 30, || {
        if guest.ui(r#"exists window "Accessibility Access" of process "universalAccessAuthWarn""#)? == "true"
        {
            return Err(Failure::Setup("The upgrade requested Accessibility again."));
        }
        Ok((handshakes(guest)? <= started).then(|| "no new startup handshake".into()))
    })
    .inspect_err(|_| match login_job(guest).and_then(|job| supervisor(&job)) {
        Ok(pid) if pid == old.supervisor => eprintln!("Old supervisor is still running"),
        Ok(_) => eprintln!("New supervisor started"),
        Err(e) => eprintln!("{e}"),
    })?;
    let upgraded = Processes::installed(guest)?;
    upgraded.replaced(old)?;
    if let Upgrade::Home { tool, .. } = upgrade {
        guest.activate(tool, "/tmp/mcmonad-new", 0)?;
        upgraded.survived_reopen(Processes::installed(guest)?, started, handshakes(guest)?)?;
        eprintln!("PASS unchanged activation kept all three mapped executables, PIDs and handshake count");
    }
    if watches {
        // Only reopen after the automatic handoff has succeeded. Force a
        // fresh Finder entry point and wait for it to finish any bootout.
        // open itself can succeed even if the launcher reports a failure.
        let log = "/tmp/mcmonad-reopen.log";
        guest.exec(
            "Reopening the upgraded app through Finder",
            &["open", "-n", "-W", "--stderr", log, &guest.path("MCMonad.app")],
        )?;
        upgraded.survived_reopen(Processes::installed(guest)?, started, handshakes(guest)?)?;
        match guest.exec("Checking the Finder launch result", &["grep", "-Fq", "[mcmonad-launcher]", log]) {
            Ok(_) => {
                return Err(Failure::Setup(
                    "The Finder launcher reported a problem or reinstalled the login job.",
                ))
            }
            Err(Failure::Tool(_, status)) if status.code() == Some(1) => (),
            Err(e) => return Err(e),
        }
        eprintln!("PASS Finder kept the upgraded supervisor, core and brain with one new handshake");
        lose_supervisor(guest, upgraded)?;
    }
    if guest.ui(r#"exists process "TextEdit""#)? != "false" {
        return Err(Failure::Setup("TextEdit must be closed before checking a fresh application launch."));
    }
    let method = match upgrade {
        Upgrade::Finder(_) => "Finder",
        Upgrade::Package(_) => "Installer",
        Upgrade::Home { .. } => "Home Manager activation",
    };
    let how = if watches { "automatically" } else { "after reopening McMonad" };
    eprintln!("PASS {method} upgrade replaced the launchd supervisor, core and brain {how}");
    Ok(())
}

#[test]
fn a_new_supervisor_alone_cannot_prove_an_upgrade() {
    let pid = |n| NonZeroU32::new(n).unwrap();
    assert_eq!(supervisor("state = running\n\tpid = 101\n").unwrap(), pid(101));
    for text in ["", "parent pid = 9", "pid = 0", "pid = 12\npid = 13", "pid = no"] {
        assert!(supervisor(text).is_err());
    }
    let old = Processes { supervisor: pid(101), core: pid(102), brain: pid(103) };
    let new = Processes { supervisor: pid(201), core: pid(202), brain: pid(203) };
    assert!(new.replaced(old).is_ok());
    assert!(new.survived_reopen(new, 4, 5).is_ok());
    for count in [3, 4, 6] {
        assert!(new.survived_reopen(new, 4, count).is_err());
    }
    for changed in [
        Processes { supervisor: old.supervisor, ..new },
        Processes { core: old.core, ..new },
        Processes { brain: old.brain, ..new },
    ] {
        assert!(changed.replaced(old).is_err());
        assert!(new.survived_reopen(changed, 4, 5).is_err());
    }
}
