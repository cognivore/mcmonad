//! awake-guard: the one root part of awake.
//!
//! AI-generated module: model Claude Opus 5.5 (`claude-opus-5-5`); reasoning
//! effort unavailable (not exposed by the harness).
//!
//! AI-assisted update (mcmonad merge: it lives in
//! MCMonadCore.app/Contents/Helpers and honours the `awake` beside it):
//! model Claude Opus 5.5 (`claude-opus-5-5`); reasoning effort unavailable
//! (not exposed by the harness).
//!
//! launchd runs it as root from inside MCMonadCore.app (an SMAppService
//! daemon that mcmonad-core registers). Every two seconds it reads the lease
//! a session writes, looks at the Mac, asks the core's `guard_step` what to
//! do, and does it: `pmset -a disablesleep 1` while a live `awake` holds an
//! unexpired lease, 0 as soon as it does not (the session ended, crashed, or
//! was killed), and `pmset sleepnow` when the session asks or when it is lost
//! with the lid closed. Only the `awake` beside this program counts. It only
//! ever undoes a setting it made itself, recorded by its marker file, which
//! also carries that knowledge across its own restarts and reboots.
//!
//! `--dry-run` prints what it would do once and changes nothing, so it can be
//! checked without root.

use std::path::{Path, PathBuf};
use std::time::Duration;
use std::{env, fs, thread};

use awake_core::{GuardPlan, GuardSight, guard_step};
use awake_native::{LEASE, now, pmset, read_lease, read_lid_closed, read_sleep_disabled, remove_if_exists, runs};

const MARKER: &str = "/var/db/de.memorici.awake.owned";

fn main() {
    let dry = env::args().any(|a| a == "--dry-run");
    let awake = match awake_beside() {
        Ok(p) => p,
        Err(e) => {
            log(&format!("cannot find awake beside the guard: {e}"));
            std::process::exit(1);
        }
    };
    log(&format!("started; honouring {}; dry-run {dry}", awake.display()));
    loop {
        match look(&awake) {
            Ok(sight) => {
                let plan = guard_step(&sight);
                if plan != GuardPlan::default() {
                    log(&format!("saw {sight:?}; plan {plan:?}"));
                    if !dry {
                        apply(&plan);
                    }
                }
            }
            Err(e) => log(&format!("could not look: {e}")),
        }
        if dry {
            return;
        }
        thread::sleep(Duration::from_secs(2));
    }
}

/// `Contents/Helpers/awake`, beside this `Contents/Helpers/awake-guard`.
fn awake_beside() -> std::io::Result<PathBuf> {
    env::current_exe()?.canonicalize()?.with_file_name("awake").canonicalize()
}

fn look(awake: &Path) -> Result<GuardSight, String> {
    let lease = read_lease();
    let holder_is_awake = lease.is_some_and(|l| runs(l.pid, awake));
    let sleep_disabled = read_sleep_disabled()?;
    let lid_closed = read_lid_closed()?;
    Ok(GuardSight {
        now: now(),
        lease,
        holder_is_awake,
        sleep_disabled,
        owned: Path::new(MARKER).exists(),
        lid_closed,
    })
}

fn apply(plan: &GuardPlan) {
    if let Some(on) = plan.set_disabled {
        match pmset(&["-a", "disablesleep", if on { "1" } else { "0" }]) {
            Ok(_) => {
                let marked = if on { fs::write(MARKER, b"awake\n") } else { remove_if_exists(MARKER) };
                if let Err(e) = marked {
                    log(&format!("marker {MARKER}: {e}"));
                }
            }
            Err(e) => log(&format!("disablesleep {on}: {e}")),
        }
    }
    if plan.remove_lease && let Err(e) = remove_if_exists(LEASE) {
        log(&format!("lease: {e}"));
    }
    if plan.sleep_now && let Err(e) = pmset(&["sleepnow"]) {
        log(&format!("sleepnow: {e}"));
    }
}

/// launchd sends stdout to the guard's log file.
fn log(line: &str) {
    println!("{} {line}", now());
}
