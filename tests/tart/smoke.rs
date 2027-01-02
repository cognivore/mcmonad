#!/usr/bin/env rust-script
//! Live, opt-in test on an Apple Silicon host. Requires Tart, Understudy
//! (including its provisioned English Tahoe understudy-base), and timeout.
//! From a trusted checkout with both apps built by nix build .#mcmonad-app
//!
//!     nix develop -c rust-script --force tests/tart/smoke.rs result/Applications
//!
//! Use --minimal for a Tall build, or --compatibility for extra live cases
//! with the desktop bundle, including native fullscreen, shared PIDs and
//! a configured hotkey reload after both a bad and a corrected edit.
//! Add --upgrade-from old/Applications to test a Finder replacement.
//! With --home-manager TOOL, run the activation helper on both pairs
//! under the disposable guest home, including a rejected configuration.
//! Pass a trusted McMonad.pkg as the first argument to upgrade through
//! macOS Installer in the guest instead. Supply two builds of the same
//! profile with different Swift executables. Only the old build gets
//! an Accessibility grant. Add --ghostty to test the desktop terminal
//! binding with the host’s /Applications/Ghostty.app.
//!
//! Authorize MCMonadCore in the disposable guest window. For headless runs
//! only, pipe the synthetic test account's password to --guest-password-stdin.
//! Never use a personal password. No other grants are needed.

mod compatibility;
mod configuration;
mod control;
mod frames;
mod guest;
mod upgrade;
use frames::{expect, App::*, Slot::*};
use guest::{wait, with_clone, Failure, Guest, Run, Upgrade};
use std::io::{self, IsTerminal, Read};
use std::num::NonZeroU32;
use std::process::ExitCode;

const CORE: &str = "MCMonadCore.app/Contents/MacOS/mcmonad-core";
const BRAIN: &str = "MCMonad.app/Contents/MacOS/mcmonad";

fn accessibility(guest: &Guest, password: Option<&[u8]>) -> Run<()> {
    guest.exec(
        "Launching the unapproved core",
        &["open", "--stderr", "/tmp/mcmonad-first.log", &guest.path("MCMonadCore.app")],
    )?;
    wait("refusal without Accessibility", 25, || {
        guest.exec(
            "Checking the initial denial",
            &["grep", "-q", "Accessibility not granted", "/tmp/mcmonad-first.log"],
        )?;
        Ok(None)
    })?;
    eprintln!("PASS core refuses to operate without Accessibility");
    let settings = r#"tell process "System Settings" to "#;
    let checkbox = r#"checkbox "MCMonadCore" of UI element 1 of row 1 of outline 1 of scroll area 1 of group 1 of scroll area 1 of group 1 of group 3 of splitter group 1 of group 1 of window "Accessibility""#;
    let value = || guest.ui(&format!("{settings}get value of {checkbox}"));
    wait("the Accessibility request from MCMonadCore", 20, || {
        let message = guest.ui(r#"tell process "universalAccessAuthWarn" to get value of every static text of window "Accessibility Access""#)?;
        Ok((!message.contains("MCMonadCore")).then(|| "a different request".into()))
    })?;
    guest.ui_step("Opening the Accessibility pane in the guest",
        r#"tell process "universalAccessAuthWarn" to click button "Open System Settings" of window "Accessibility Access""#)?;
    wait("the disabled MCMonadCore checkbox", 30, || {
        Ok((value()? != "0").then(|| "no unchecked row".into()))
    })?;
    if let Some(password) = password {
        guest.ui_step("Selecting the unchecked MCMonadCore row", &format!("{settings}click {checkbox}"))?;
        wait("the guest's focused secure field", 15, || {
            let sheet = guest.ui(r#"tell process "System Settings" to get {frontmost, name of window 1, subrole of (first text field of sheet 1 of window "Accessibility" whose focused is true), name of button "Modify Settings" of sheet 1 of window 1}"#)?;
            Ok((sheet != "true, Accessibility, AXSecureTextField, Modify Settings")
                .then(|| "an unexpected sheet or focus".into()))
        })?;
        guest.type_into_sheet(password)?;
        guest.ui_step("Confirming the guest Accessibility change",
            r#"tell process "System Settings" to click button "Modify Settings" of sheet 1 of window "Accessibility""#)?;
    } else {
        eprintln!("Enable only MCMonadCore in the guest's Accessibility pane and leave the pane open.");
    }
    wait("the MCMonadCore Accessibility grant", if password.is_some() { 15 } else { 180 }, || {
        Ok((value()? != "1").then(|| "unchecked".into()))
    })?;
    guest.ui_step(
        "Closing the verified Accessibility pane",
        r#"tell process "System Settings" to click button 1 of window "Accessibility""#,
    )?;
    guest.exec("Closing the first-launch alert", &["pkill", "-TERM", "-x", "-f", &guest.pattern(CORE)])?;
    Ok(())
}

fn permission_request(guest: &Guest) -> Run<bool> {
    Ok(guest.ui(r#"exists window 1 of process "UserNotificationCenter""#)? == "true"
        && guest
            .ui(r#"tell process "UserNotificationCenter" to get value of every static text of window 1"#)?
            .contains("MCMonadCore"))
}

fn recording_pane(guest: &Guest) -> Run<bool> {
    Ok(guest.ui(r#"exists window "Screen & System Audio Recording" of process "System Settings""#)? == "true")
}

fn dismiss_optional(guest: &Guest) -> Run<()> {
    // Never grant microphone, speech or screen recording for this test.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
    while std::time::Instant::now() < deadline {
        if permission_request(guest)? {
            let buttons = guest
                .ui(r#"tell process "UserNotificationCenter" to get name of every button of window 1"#)?;
            let name = buttons
                .split(", ")
                .find(|s| matches!(*s, "Don’t Allow" | "Deny" | "Cancel"))
                .ok_or(Failure::Setup("No safe denial button in the guest permission prompt."))?;
            guest.ui(&format!(
                r#"tell process "UserNotificationCenter" to click button "{name}" of window 1"#
            ))?;
            wait("permission prompt dismissal", 8, || {
                Ok(permission_request(guest)?.then(|| "prompt still open".into()))
            })?;
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
    }
    if recording_pane(guest)? {
        guest.ui(
            r#"tell process "System Settings" to click button 1 of window "Screen & System Audio Recording""#,
        )?;
    }
    Ok(())
}

enum Action {
    LaunchTerminal,
    ShiftToThree,
    FocusNext,
    CloseFocused,
    ViewOne,
    ViewTwo,
    ShiftToOne,
    ShiftToTwo,
}
use Action::*;

impl Guest<'_> {
    fn press(&self, action: Action) -> Run<()> {
        self.ui(match action {
            LaunchTerminal => "key code 36 using {option down, shift down}",
            ShiftToThree => "key code 20 using {option down, shift down}",
            FocusNext => "key code 38 using option down",
            CloseFocused => "key code 8 using {option down, shift down}",
            ViewOne => "key code 18 using option down",
            ViewTwo => "key code 19 using option down",
            ShiftToOne => "key code 18 using {option down, shift down}",
            ShiftToTwo => "key code 19 using {option down, shift down}",
        })
        .map(drop)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Mode {
    Desktop,
    Minimal,
    Compatibility,
}

fn check_minimal(guest: &Guest) -> Run<()> {
    let ui = guest.ui(r#"get {count menu bars, count windows} of (first process whose bundle identifier is "com.mcmonad.core")"#)?;
    if ui != "0, 0" {
        return Err(Failure::Setup("The minimal core unexpectedly exposed a menu or window."));
    }
    if recording_pane(guest)? || permission_request(guest)? {
        return Err(Failure::Setup("The minimal core requested an optional permission."));
    }
    eprintln!("PASS no minimal core menu, window or additional permission prompt");
    Ok(())
}

// A previous bootstrap may have left a file without a loaded login job.
fn stale_login(guest: &Guest) -> Run<()> {
    guest
        .exec("Creating the guest agent directory", &["mkdir", "-p", "/Users/admin/Library/LaunchAgents"])?;
    guest.exec(
        "Simulating a plist left by an interrupted install",
        &["touch", "/Users/admin/Library/LaunchAgents/com.mcmonad.agent.plist"],
    )?;
    Ok(())
}

fn login_target(guest: &Guest) -> Run<String> {
    let uid = guest
        .exec("Checking the login user", &["id", "-u", "admin"])?
        .parse::<NonZeroU32>()
        .map_err(|_| Failure::Setup("Expected a non-root guest login."))?;
    Ok(format!("gui/{uid}/com.mcmonad.agent"))
}

fn login_job(guest: &Guest) -> Run<String> {
    let job = login_target(guest)?;
    let details = guest.exec("Checking the login agent", &["launchctl", "print", &job])?;
    if !details.lines().any(|line| line.trim() == "state = running") {
        return Err(Failure::Setup("Finder left the window manager outside the login agent."));
    }
    Ok(details)
}

fn app_pid(guest: &Guest, path: &str) -> Run<NonZeroU32> {
    process_id(guest, &guest.pattern(path))
}

fn process_id(guest: &Guest, pattern: &str) -> Run<NonZeroU32> {
    guest
        .exec("Identifying the guest process", &["pgrep", "-x", "-f", pattern])?
        .parse()
        .map_err(|_| Failure::Setup("Expected exactly one app process."))
}

// A socket pathname and a new PID can both precede registration.
// Restore logs the workspace mode after registering hotkeys and receiving
// the query-windows reply. Later screen changes omit the mode.
fn handshakes(guest: &Guest) -> Run<u32> {
    guest
        .exec(
            "Counting completed startup handshakes",
            &[
                "grep",
                "-Ec",
                r"mcmonad: screens .* \((affine|classic)\)$",
                "/Users/admin/Library/Logs/mcmonad.log",
            ],
        )?
        .parse()
        .map_err(|_| Failure::Setup("Missing the brain's startup count."))
}

fn restart(guest: &Guest, which: &str, path: &str) -> Run<()> {
    eprintln!("Restarting {which}");
    let started = handshakes(guest)?;
    let old = app_pid(guest, path)?;
    guest.exec("Stopping one bundled process", &["pkill", "-TERM", "-x", "-f", &guest.pattern(path)])?;
    wait("the launcher to replace the stopped process", 20, || {
        Ok((app_pid(guest, path)? == old).then(|| "the old PID".into()))
    })?;
    wait("the restarted brain and daemon to reconnect", 20, || {
        let count = handshakes(guest)?;
        Ok((count <= started).then(|| format!("no handshake after start {started}")))
    })?;
    // The handshake precedes initialLayout. Leave the desktop untouched
    // through the 600 ms focus settling interval before sampling AX.
    std::thread::sleep(std::time::Duration::from_millis(750));
    Ok(())
}

fn log_count(guest: &Guest, path: &str, marker: &str) -> Run<u64> {
    match guest.exec("Counting guest events", &["grep", "-Fc", marker, path]) {
        Ok(raw) => raw.parse().map_err(|_| Failure::Setup("Expected a numeric guest event count.")),
        Err(Failure::Tool(_, status)) if status.code() == Some(1) => Ok(0),
        Err(error) => Err(error),
    }
}

// AX focus can follow a click even if the passive tap was never attached.
// Check delivery to the brain as well as pass-through to the application.
fn click_textedit(guest: &Guest) -> Run<()> {
    let count = || log_count(guest, "/Users/admin/Library/Logs/mcmonad.log", "EVENT: UserMouseDown");
    let before = count()?;
    guest.click(320, 540)?;
    wait("one mouse-down reaching the brain", 6, || {
        let after = count()?;
        Ok((after.checked_sub(before) != Some(1)).then(|| format!("Click counts {before} then {after}")))
    })
}

// Drive the real binding and the AppKit field. Keep the probes in the
// disposable guest and never retain the contents of a window on failure.
fn launcher(guest: &Guest) -> Run<()> {
    let core = r#"(first process whose bundle identifier is "com.mcmonad.core")"#;
    let field = |mode: &str, query: &str| {
        let request = format!(
            r#"tell window 1 of {core} to get {{value of text field 1, focused of text field 1, value of every static text}}"#
        );
        wait("a focused launcher search with the expected mode and query", 8, || {
            let state = guest.ui(&request)?;
            let matches = state.starts_with(&format!("{query}, true, "))
                && state.split(", ").any(|part| part == mode);
            Ok((!matches).then(|| format!("Waiting for {mode}")))
        })
    };
    guest.ui("key code 35 using option down")?;
    field("RUN", "")?;
    guest.ui("key code 48")?;
    field("WINDOWS", "")?;
    guest.ui("key code 48 using shift down")?;
    field("RUN", "")?;
    guest.ui(r#"keystroke "timer""#)?;
    field("RUN", "timer")?;
    guest.ui("key code 36")?;
    field("TIMER", "")?;
    guest.ui("key code 53")?;
    field("RUN", "")?;
    guest.ui(r#"keystroke "term""#)?;
    field("RUN", "term")?;
    guest.ui("key code 35 using {option down, control down}")?;
    field("RUN", "!term")?;
    guest.ui(r#"keystroke "z""#)?;
    field("RUN", "!termz")?;
    guest.ui("key code 35 using {option down, control down}")?;
    expect(
        guest,
        "launcher cycles modes, cancels a timer, keeps the query and restores focus",
        Some(Terminal),
        &[(Terminal, Full)],
    )?;

    // Terminal exposes a submenu of profiles. The launcher must press
    // the Command-N item rather than relaunching the existing window.
    guest.ui("key code 35 using {option down, control down}")?;
    field("RUN", "!")?;
    guest.ui(r#"keystroke "terminal""#)?;
    field("RUN", "!terminal")?;
    guest.ui("key code 36")?;
    expect(
        guest,
        "the launcher opens a second Terminal through its profile menu",
        Some(Terminal),
        &[(Terminal, Left), (PreviousTerminal, Wide)],
    )?;
    guest.press(CloseFocused)?;
    expect(guest, "closing the new Terminal restores the first one", Some(Terminal), &[(Terminal, Full)])?;

    let icon = format!("menu bar item 1 of last menu bar of {core}");
    guest.ui(&format!("click {icon}"))?;
    let search = format!(r#"menu item "Search windows…" of menu 1 of {icon}"#);
    wait("the desktop menu to offer window search", 8, || {
        Ok((guest.ui(&format!("exists {search}"))? != "true").then(|| "Search item absent".to_owned()))
    })?;
    guest.ui(&format!("click {search}"))?;
    field("WINDOWS", "")?;
    guest.ui("key code 53")?;
    expect(guest, "the menu opens window search and returns to Terminal", Some(Terminal), &[(Terminal, Full)])?;

    // The guest starts with one desktop icon and no user timers.
    // Cancel only the row for the timer just created.
    let items = |count| {
        wait("the expected number of status items", 8, || {
            let actual = guest.ui(&format!("count menu bar items of last menu bar of {core}"))?;
            Ok((actual != format!("{count}")).then(|| format!("Expected {count} status items")))
        })
    };
    items(1)?;
    guest.ui("key code 35 using option down")?;
    field("RUN", "")?;
    guest.ui(r#"keystroke "timer 27 fixturetea""#)?;
    field("RUN", "timer 27 fixturetea")?;
    guest.ui("key code 36")?;
    items(2)?;
    for index in 1..=2 {
        let icon = format!("menu bar item {index} of last menu bar of {core}");
        guest.ui(&format!("click {icon}"))?;
        let row = format!(r#"(first menu item of menu 1 of {icon} whose name contains "fixturetea")"#);
        if guest.ui(&format!("exists {row}"))? == "true" {
            guest.ui(&format!("click {row}"))?;
            break;
        }
        guest.ui("key code 53")?;
    }
    items(1)?;
    expect(guest, "the timer menu cancels the named countdown", Some(Terminal), &[(Terminal, Full)])?;

    // Reject the confirmation before a search can send anything. Escape
    // must reach the sheet, then the field, exactly once each.
    guest.ui("key code 35 using option down")?;
    field("RUN", "")?;
    guest.ui(r#"keystroke "where is draft""#)?;
    field("RUN", "where is draft")?;
    guest.ui("key code 36")?;
    let sheets = format!("count sheets of window 1 of {core}");
    wait("the confirmation sheet", 8, || {
        Ok((guest.ui(&sheets)? != "1").then(|| "No confirmation sheet".into()))
    })?;
    guest.ui("key code 53")?;
    wait("the closed confirmation sheet", 8, || {
        Ok((guest.ui(&sheets)? != "0").then(|| "Sheet still open".into()))
    })?;
    field("RUN", "where is draft")?;
    guest.ui("key code 53")?;
    expect(guest, "the search sheet and launcher cancel independently", Some(Terminal), &[(Terminal, Full)])?;

    // Give Terminal a settled AX focus after the sheet. No capture is taken.
    guest.click(320, 540)?;
    std::thread::sleep(std::time::Duration::from_millis(750));
    let focuses = || log_count(guest, "/Users/admin/Library/Logs/mcmonad-core.log", " src=cmdFocusSLPS ");
    guest.ui("key code 35 using option down")?;
    field("RUN", "")?;
    guest.ui(r#"keystroke "3 scr""#)?;
    field("RUN", "3 scr")?;
    let before = focuses()?;
    guest.ui("key code 36")?;
    wait("the region picker", 8, || {
        let labels = guest.ui(&format!("value of every static text of window 1 of {core}"))?;
        Ok((!labels.contains("Drag a region")).then(|| "No region hint".into()))
    })?;
    let picking = focuses()?;
    guest.ui("key code 53")?;
    expect(guest, "Escape cancels region selection and restores focus", Some(Terminal), &[(Terminal, Full)])?;
    wait("focus to return only once and only after region selection", 4, || {
        let after = focuses()?;
        Ok((picking != before || after.checked_sub(before) != Some(1))
            .then(|| format!("Focus counts {before} before selection, {picking} during, {after} after Escape")))
    })?;
    eprintln!("PASS region selection restores focus exactly once");
    Ok(())
}

fn desktop(guest: &Guest, mode: Mode, ghostty: bool) -> Run<()> {
    let (left, right) = if mode == Mode::Minimal { (Master, Stack) } else { (Left, Wide) };
    // Restrict the opt-in to this launch. Running the supervisor directly
    // keeps it on brain restarts without changing the guest's launchd domain.
    let app = guest.path("MCMonad.app");
    let launch: &[&str] = if mode == Mode::Compatibility {
        &[
            "open",
            "--env",
            "MCMONAD_WORKSPACE_CONTROL=1",
            "--env",
            "MCMONAD_DEBUG=1",
            &app,
            "--args",
            "--daemon",
        ]
    } else {
        &["open", &app]
    };
    if mode == Mode::Minimal {
        stale_login(guest)?;
    }
    guest.exec("Launching the bundled window manager", launch)?;
    guest.exec("Opening Terminal", &["open", "-a", "Terminal"])?;
    if mode != Mode::Minimal {
        dismiss_optional(guest)?;
    }
    expect(guest, "Terminal fills the work area", None, &[(Terminal, Full)])?;
    if mode == Mode::Minimal {
        login_job(guest)?;
        eprintln!("PASS Finder starts the launchd job even with a stale plist");
        check_minimal(guest)?;
    }
    if let Some(target) = guest.upgrade {
        upgrade::exercise(guest, target)?;
        if mode == Mode::Minimal {
            check_minimal(guest)?;
        } else {
            dismiss_optional(guest)?;
        }
    }
    if mode == Mode::Compatibility {
        launcher(guest)?;
    }
    if ghostty {
        guest.install_ghostty()?;
        guest.press(LaunchTerminal)?;
        expect(
            guest,
            "Option-Shift-Return tiles a new Ghostty window beside Terminal",
            Some(Ghostty),
            &[(Ghostty, Left), (Terminal, Wide)],
        )?;
        guest.press(ShiftToThree)?;
        expect(
            guest,
            "Ghostty parks on a separate workspace",
            Some(Terminal),
            &[(Terminal, Full), (Ghostty, Parked)],
        )?;
    }
    guest.exec("Creating a blank TextEdit document", &["touch", "/tmp/mcmonad-note.txt"])?;
    guest.exec("Opening TextEdit", &["open", "-a", "TextEdit", "/tmp/mcmonad-note.txt"])?;
    let first = [(TextEdit, left), (Terminal, right)];
    expect(guest, "TextEdit tiles beside Terminal", Some(TextEdit), &first)?;
    if guest.upgrade.is_some() {
        eprintln!("PASS the upgraded pair tiles a fresh app with the original Accessibility grant");
    }
    guest.press(FocusNext)?;
    expect(guest, "focus moves without swapping the tiles", Some(Terminal), &first)?;
    if mode == Mode::Compatibility {
        click_textedit(guest)?;
        expect(guest, "one click reaches the brain and focuses TextEdit", Some(TextEdit), &first)?;
        guest.press(FocusNext)?;
        expect(guest, "keyboard navigation resumes from the clicked tile", Some(Terminal), &first)?;
    }
    guest.press(ShiftToTwo)?;
    expect(guest, "shifting Terminal parks it", Some(TextEdit), &[(Terminal, Parked), (TextEdit, Full)])?;
    // An AX raise can succeed while the previous app keeps the keyboard.
    // Check both directions after each destination has already been parked.
    for visit in 0..2 {
        if visit > 0 {
            guest.press(ViewOne)?;
            expect(guest, "workspace 1 reveals TextEdit", Some(TextEdit), &[(Terminal, Parked), (TextEdit, Full)])?;
        }
        guest.press(ViewTwo)?;
        expect(guest, "workspace 2 reveals Terminal", Some(Terminal), &[(Terminal, Full), (TextEdit, Parked)])?;
    }
    guest.press(ShiftToOne)?;
    expect(guest, "the empty workspace shows neither app", None, &[(Terminal, Parked), (TextEdit, Parked)])?;
    guest.press(ViewOne)?;
    expect(guest, "workspace 1 recovers both tiles", Some(Terminal), &[(Terminal, left), (TextEdit, right)])?;

    guest.exec("Creating a local folder", &["mkdir", "/tmp/mcmonad-folder"])?;
    guest.exec("Opening Finder", &["open", "/tmp/mcmonad-folder"])?;
    let three = if mode == Mode::Minimal {
        [(Finder, Master), (Terminal, StackTop), (TextEdit, StackBottom)]
    } else {
        [(Terminal, Left), (Finder, Middle), (TextEdit, Right)]
    };
    expect(guest, "all three apps occupy their layout slots", Some(Finder), &three)?;
    guest.press(ShiftToTwo)?;
    let pair = [(Terminal, left), (TextEdit, right), (Finder, Parked)];
    expect(guest, "shifting Finder returns the pair", Some(Terminal), &pair)?;
    for (which, path) in [("Swift daemon", CORE), ("Haskell brain", BRAIN)] {
        // Restoring the first tile by default would mask a lost selection.
        guest.press(FocusNext)?;
        expect(guest, "TextEdit owns focus before restart", Some(TextEdit), &pair)?;
        restart(guest, which, path)?;
        expect(guest, "restart preserves TextEdit focus before switching views", Some(TextEdit), &pair)?;
        guest.press(FocusNext)?;
        expect(guest, "one focus step returns to Terminal after restart", Some(Terminal), &pair)?;
        guest.press(ViewTwo)?;
        expect(
            guest,
            "workspace 2 still contains only Finder",
            Some(Finder),
            &[(Terminal, Parked), (Finder, Full), (TextEdit, Parked)],
        )?;
        guest.press(ViewOne)?;
        expect(guest, "workspace 1 retains its pair after restart", Some(Terminal), &pair)?;
        if mode == Mode::Minimal {
            check_minimal(guest)?;
        }
    }
    if mode == Mode::Compatibility {
        compatibility::exercise(guest)?;
        configuration::exercise(guest)?;
    }
    Ok(())
}

struct Options {
    initial: String,
    upgrade_to: Option<String>,
    activation: Option<String>,
    mode: Mode,
    headless: bool,
    ghostty: bool,
}

fn options(mut args: impl Iterator<Item = String>) -> Run<Options> {
    let usage = "Usage: rust-script --force tests/tart/smoke.rs (Applications | McMonad.pkg) [--minimal | --compatibility] [--upgrade-from OLD/Applications [--home-manager TOOL]] [--ghostty] [--guest-password-stdin]. Packages require --upgrade-from. Upgrades exclude --compatibility.";
    let path = |arg: &String| !arg.is_empty() && !arg.starts_with("--");
    let apps = args.next().filter(path).ok_or(Failure::Setup(usage))?;
    let mut upgrade_from = None;
    let mut activation = None;
    let mut mode = Mode::Desktop;
    let mut headless = false;
    let mut ghostty = false;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--minimal" if mode == Mode::Desktop => mode = Mode::Minimal,
            "--compatibility" if mode == Mode::Desktop && upgrade_from.is_none() => {
                mode = Mode::Compatibility
            }
            "--upgrade-from" if mode != Mode::Compatibility && upgrade_from.is_none() => {
                upgrade_from = Some(args.next().filter(path).ok_or(Failure::Setup(usage))?);
            }
            "--home-manager" if activation.is_none() => {
                activation = Some(args.next().filter(path).ok_or(Failure::Setup(usage))?);
            }
            "--ghostty" if !ghostty => ghostty = true,
            "--guest-password-stdin" if !headless && !io::stdin().is_terminal() => headless = true,
            _ => return Err(Failure::Setup(usage)),
        }
    }
    if activation.is_some() && (mode != Mode::Desktop || upgrade_from.is_none() || apps.ends_with(".pkg")) {
        return Err(Failure::Setup(
            "Home activation needs two desktop Applications directories and --upgrade-from.",
        ));
    }
    let (initial, upgrade_to) = match upgrade_from {
        Some(old) => (old, Some(apps)),
        None if apps.ends_with(".pkg") => return Err(Failure::Setup(usage)),
        None => (apps, None),
    };
    if ghostty && mode != Mode::Desktop {
        return Err(Failure::Setup("The Ghostty shortcut check needs the standard desktop configuration."));
    }
    Ok(Options { initial, upgrade_to, activation, mode, headless, ghostty })
}

#[test]
fn upgrade_grants_only_the_old_pair_and_requires_a_finder_launch() {
    let parse = |args: &[&str]| options(args.iter().map(|s| s.to_string()));
    let old = "previous release/Applications";
    let new = "next release/Applications";
    let upgrade = parse(&[new, "--upgrade-from", old]).unwrap();
    assert_eq!(upgrade.initial, old);
    assert_eq!(upgrade.upgrade_to.as_deref(), Some(new));
    assert_eq!(upgrade.mode, Mode::Desktop);
    let package = "next release/McMonad Preview.pkg";
    assert_eq!(parse(&[package, "--upgrade-from", old]).unwrap().upgrade_to.as_deref(), Some(package));
    let tool = "tools/activation helper";
    let home = parse(&[new, "--home-manager", tool, "--upgrade-from", old]).unwrap();
    assert_eq!(home.activation.as_deref(), Some(tool));
    assert_eq!(home.initial, old);
    assert_eq!(home.upgrade_to.as_deref(), Some(new));
    assert!(parse(&[new, "--home-manager", tool]).is_err());
    assert!(parse(&[new, "--home-manager", tool, "--upgrade-from", old, "--minimal"]).is_err());
    assert!(parse(&[new, "--upgrade-from", old, "--home-manager"]).is_err());
    assert!(parse(&[new, "--upgrade-from", old, "--home-manager", tool, "--home-manager", tool]).is_err());
    assert!(parse(&[package, "--home-manager", tool, "--upgrade-from", old]).is_err());
    assert!(parse(&[package]).is_err());
    assert!(parse(&[package, "--ghostty", "--upgrade-from", old]).unwrap().ghostty);
    assert!(parse(&[new, "--ghostty", "--minimal"]).is_err());
    assert!(parse(&[new, "--compatibility", "--ghostty"]).is_err());
    assert_eq!(parse(&[new, "--minimal", "--upgrade-from", old]).unwrap().mode, Mode::Minimal);
    assert_eq!(parse(&[new, "--upgrade-from", old, "--minimal"]).unwrap().mode, Mode::Minimal);
    assert!(parse(&[new, "--compatibility"]).unwrap().upgrade_to.is_none());
    assert!(parse(&[new, "--upgrade-from", old, "--compatibility"]).is_err());
    assert!(parse(&[new, "--compatibility", "--upgrade-from", old]).is_err());
    assert!(parse(&[new, "--upgrade-from", old, "--upgrade-from", old]).is_err());
    assert!(parse(&[new, "--upgrade-from", "--minimal"]).is_err());
    assert!(parse(&[new, "--upgrade-from"]).is_err());
}

fn run() -> Run<()> {
    let Options { initial, upgrade_to, activation, mode, headless, ghostty } =
        options(std::env::args().skip(1))?;
    let upgrade_to = upgrade_to.as_deref().map(|s| Upgrade::read(s, activation.as_deref())).transpose()?;
    let mut password = if headless {
        let mut bytes = Vec::new();
        io::stdin().take(258).read_to_end(&mut bytes).map_err(|e| Failure::Io("Reading fixture input", e))?;
        if bytes.last() == Some(&b'\n') {
            bytes.pop();
        }
        if bytes.is_empty()
            || bytes.len() > 256
            || bytes.iter().any(u8::is_ascii_control)
            || std::str::from_utf8(&bytes).is_err()
        {
            return Err(Failure::Setup(
                "Provide one non-empty synthetic guest password on stdin, up to 256 UTF-8 bytes.",
            ));
        }
        Some(bytes)
    } else {
        None
    };
    with_clone(&initial, upgrade_to, password.is_none(), |guest| {
        let grant = accessibility(guest, password.as_deref());
        if let Some(mut bytes) = password.take() {
            bytes.fill(0);
        }
        grant?;
        desktop(guest, mode, ghostty)
    })
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => {
            eprintln!("PASS McMonad exercised in a fresh Tart guest and the clone removed.");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("Tart test incomplete. {e} Check the guest prerequisites before retrying.");
            ExitCode::FAILURE
        }
    }
}
