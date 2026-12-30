//! Replace a live Finder installation without stopping it or touching the
//! Accessibility pane again. A process can keep its argv after a rename.

use crate::guest::{wait, Failure, Guest, Run, Upgrade};
use crate::{app_pid, handshakes, login_job, BRAIN, CORE};
use std::num::NonZeroU32;

fn supervisor(details: &str) -> Run<NonZeroU32> {
    let mut pids = details.lines().filter_map(|line| line.trim().strip_prefix("pid = "));
    match (pids.next().and_then(|s| s.parse().ok()), pids.next()) {
        (Some(pid), None) => Ok(pid),
        _ => Err(Failure::Setup("Expected one positive supervisor PID in the running launchd job.")),
    }
}

#[derive(Clone, Copy)]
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
            (active.supervisor, "/Applications/MCMonad.app/Contents/MacOS/mcmonad-launcher"),
            (active.core, "/Applications/MCMonadCore.app/Contents/MacOS/mcmonad-core"),
            (active.brain, "/Applications/MCMonad.app/Contents/MacOS/mcmonad"),
        ] {
            guest.exec(
                "Checking the process maps the installed executable",
                &["/usr/sbin/lsof", "-nP", "-a", "-p", &pid.to_string(), "-d", "txt", "-t", "--", file],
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
}

pub fn exercise(guest: &Guest, upgrade: Upgrade) -> Run<()> {
    guest.stage_upgrade(upgrade)?;
    let old = Processes::installed(guest)?;
    let started = handshakes(guest)?;
    // Unmarked installations predate automatic replacement detection.
    // Reopening the app is the migration path for those versions only.
    let watches = match guest.exec(
        "Checking whether the old launcher supports live upgrades",
        &["test", "-f", "/Applications/MCMonad.app/Contents/Resources/mcmonad-build"],
    ) {
        Ok(_) => true,
        Err(Failure::Tool(_, status)) if status.code() == Some(1) => false,
        Err(e) => return Err(e),
    };
    guest.replace_pair(upgrade)?;
    if !watches {
        guest.exec("Reopening the replacement through Finder", &["open", "/Applications/MCMonad.app"])?;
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
    Processes::installed(guest)?.replaced(old)?;
    if guest.ui(r#"exists process "TextEdit""#)? != "false" {
        return Err(Failure::Setup("TextEdit must be closed before checking a fresh application launch."));
    }
    let method = match upgrade {
        Upgrade::Finder(_) => "Finder",
        Upgrade::Package { .. } => "Installer",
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
    assert!(Processes { supervisor: old.supervisor, ..new }.replaced(old).is_err());
    assert!(Processes { core: old.core, ..new }.replaced(old).is_err());
    assert!(Processes { brain: old.brain, ..new }.replaced(old).is_err());
}
