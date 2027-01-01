//! `awake`: keep the Mac awake, locked and dark with the lid closed, for a
//! while; then it goes to sleep.
//!
//! AI-generated module: model Claude Opus 5.5 (`claude-opus-5-5`); reasoning
//! effort unavailable (not exposed by the harness).
//!
//! AI-assisted update (lengths such as 2h and 1h30m, and `check --json` for
//! mcmonad's launcher): model Claude Opus 5.5 (`claude-opus-5-5`); reasoning
//! effort unavailable (not exposed by the harness).
//!
//! ```text
//! awake <length> [--floor <percent>] [--json]
//! awake check [<length>] [--floor <percent>] [--json]
//! awake stop
//! ```
//!
//! A length is minutes (`90`), hours (`2h`) or both (`1h30m`); it may span
//! words (`1h 30m`). A session runs in the foreground until time, the
//! battery floor (default 20%) or the heat ends it, and then puts the Mac to
//! sleep. Ctrl-C, or `awake stop` from elsewhere, ends it early without
//! sleeping. With `--json` it prints protocol-1 report lines for mcmonad and
//! also ends when stdin closes. `awake check` says what it sees of the Mac
//! and what a session would do (with `--json`, one report in phase `ready`,
//! `refused` or `failed`), and changes nothing. The root guard beside this
//! program in MCMonadCore.app is what actually holds sleep off; it honours
//! only the `awake` beside it.

use awake_core::{DEFAULT_FLOOR, Phase, Report};
use awake_native::{
    Host as _, NATIVE_PACE, Native, Output, check, read_lease, run_session, runs, stop_on_signals, stop_when_stdin_closes,
    this_exe,
};

const USAGE: &str = "usage: awake <length> [--floor <percent>] [--json] | awake check [<length>] [--floor <percent>] [--json] | awake stop\n       a length is minutes (90), hours (2h) or both (1h30m)";
const NEED_LENGTH: &str = "say how long, for example `awake 90` or `awake 2h`";

/// What `awake check` plans when no length is given.
const CHECK_LENGTH: &str = "30";

#[derive(Debug, PartialEq, Eq)]
enum Command {
    Session { length: String, floor: u8, output: Output },
    Check { length: String, floor: u8, output: Output },
    Stop,
}

fn parse(args: &[String]) -> Result<Command, String> {
    let (checking, rest) = match args.split_first() {
        Some((first, rest)) if first == "check" => (true, rest),
        Some((first, rest)) if first == "stop" => {
            return if rest.is_empty() { Ok(Command::Stop) } else { Err("`stop` takes nothing more".into()) };
        }
        Some(_) => (false, args),
        None => return Err(NEED_LENGTH.into()),
    };
    let mut length: Vec<&str> = Vec::new();
    let (mut floor, mut output) = (DEFAULT_FLOOR, Output::Words);
    let mut it = rest.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--json" => output = Output::Json,
            "--floor" => {
                let p = it.next().ok_or("--floor needs a percent")?;
                floor = p.parse::<u8>().map_err(|_| format!("{p:?} is not a percent"))?;
            }
            option if option.starts_with("--") => return Err(format!("{option:?} is not an option")),
            word => length.push(word),
        }
    }
    let length = length.join(" ");
    match (checking, length.is_empty()) {
        (true, true) => Ok(Command::Check { length: CHECK_LENGTH.into(), floor, output }),
        (true, false) => Ok(Command::Check { length, floor, output }),
        (false, true) => Err(NEED_LENGTH.into()),
        (false, false) => Ok(Command::Session { length, floor, output }),
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if matches!(args.first().map(String::as_str), Some("-h" | "--help")) {
        println!("{USAGE}");
        return;
    }
    let command = match parse(&args) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("awake: {e}\n{USAGE}");
            std::process::exit(64);
        }
    };
    let code = match command {
        Command::Stop => stop(),
        Command::Check { length, floor, output } => {
            let host = Native::new(output);
            let c = check(&host, &length, floor);
            if output == Output::Words && let Some(seen) = &c.seen {
                println!("{seen}");
            }
            host.report(&c.report);
            if c.report.phase == Phase::Ready { 0 } else { 2 }
        }
        Command::Session { length, floor, output } => {
            let host = Native::new(output);
            match awake_core::parse_minutes(&length) {
                Ok(minutes) => {
                    stop_on_signals();
                    if output == Output::Json {
                        stop_when_stdin_closes();
                    }
                    run_session(&host, NATIVE_PACE, minutes, floor).code()
                }
                Err(e) => {
                    host.report(&Report::new(Phase::Refused, e.to_string()));
                    2
                }
            }
        }
    };
    std::process::exit(code);
}

/// Ask the running session, if any, to stop.
fn stop() -> i32 {
    let Some(lease) = read_lease().filter(|l| this_exe().is_some_and(|exe| runs(l.pid, &exe))) else {
        println!("awake: no session is running");
        return 0;
    };
    let Ok(pid) = i32::try_from(lease.pid) else { return 1 };
    // SAFETY: plain kill(2) on a pid just seen to run this program.
    if unsafe { libc::kill(pid, libc::SIGTERM) } == 0 {
        println!("awake: asked the session (pid {pid}) to stop; normal sleep comes back");
        0
    } else {
        eprintln!("awake: could not signal pid {pid}: {}", std::io::Error::last_os_error());
        1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(xs: &[&str]) -> Vec<String> {
        xs.iter().map(|s| (*s).into()).collect()
    }

    #[test]
    fn parses_cli_modes_options_and_errors() {
        assert_eq!(
            parse(&args(&["1h", "30m", "--floor", "30", "--json"])),
            Ok(Command::Session { length: "1h 30m".into(), floor: 30, output: Output::Json })
        );
        assert_eq!(
            parse(&args(&["check"])),
            Ok(Command::Check { length: CHECK_LENGTH.into(), floor: DEFAULT_FLOOR, output: Output::Words })
        );
        assert_eq!(
            parse(&args(&["check", "2h", "--json"])),
            Ok(Command::Check { length: "2h".into(), floor: DEFAULT_FLOOR, output: Output::Json })
        );
        assert_eq!(parse(&args(&["stop"])), Ok(Command::Stop));
        for bad in [&[][..], &["--json"], &["stop", "now"], &["--floor"], &["--floor", "x"], &["--bogus"]] {
            assert!(parse(&args(bad)).is_err(), "{bad:?}");
        }
    }
}
