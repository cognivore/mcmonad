#!/usr/bin/env rust-script
//! Live, opt-in test on an Apple Silicon host. Requires Tart, Understudy
//! (including its provisioned English Tahoe understudy-base), and timeout.
//! From a trusted checkout with both apps built by nix build .#mcmonad-app
//!
//!     nix develop -c rust-script tests/tart/smoke.rs result/Applications
//!
//! Authorize MCMonadCore in the disposable guest window. For headless runs
//! only, pipe the synthetic test account's password to --guest-password-stdin.
//! Never use a personal password. No other grants are needed.

mod frames;
mod guest;
use frames::{expect, App::*, Slot::*};
use guest::{wait, with_clone, Failure, Guest, Run};
use std::io::{self, IsTerminal, Read};
use std::process::ExitCode;

const CORE: &str = "/Applications/MCMonadCore[.]app/Contents/MacOS/mcmonad-core";
const BRAIN: &str = "/Applications/MCMonad[.]app/Contents/MacOS/mcmonad";

fn accessibility(guest: &Guest, password: Option<&[u8]>) -> Run<()> {
    guest.exec(
        "Launching the unapproved core",
        &["open", "--stderr", "/tmp/mcmonad-first.log", "/Applications/MCMonadCore.app"],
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
    guest.ui(r#"tell process "universalAccessAuthWarn" to click button "Open System Settings" of window "Accessibility Access""#)?;
    wait("the disabled MCMonadCore checkbox", 30, || Ok((value()? != "0").then(|| "no unchecked row".into())))?;
    if let Some(password) = password {
        guest.ui(&format!("{settings}click {checkbox}"))?;
        wait("the guest's focused secure field", 15, || {
            let sheet = guest.ui(r#"tell process "System Settings" to get {frontmost, name of window 1, subrole of (first text field of sheet 1 of window "Accessibility" whose focused is true), name of button "Modify Settings" of sheet 1 of window 1}"#)?;
            Ok((sheet != "true, Accessibility, AXSecureTextField, Modify Settings")
                .then(|| "an unexpected sheet or focus".into()))
        })?;
        guest.type_into_sheet(password)?;
        guest.ui(r#"tell process "System Settings" to click button "Modify Settings" of sheet 1 of window "Accessibility""#)?;
    } else {
        eprintln!("Enable only MCMonadCore in the guest's Accessibility pane and leave the pane open.");
    }
    wait("the MCMonadCore Accessibility grant", if password.is_some() { 15 } else { 180 }, || {
        Ok((value()? != "1").then(|| "unchecked".into()))
    })?;
    guest.ui(r#"tell process "System Settings" to click button 1 of window "Accessibility""#)?;
    guest.exec("Closing the first-launch alert", &["pkill", "-TERM", "-x", "-f", CORE])?;
    Ok(())
}

fn dismiss_optional(guest: &Guest) -> Run<()> {
    // Never grant microphone, speech or screen recording for this test.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
    while std::time::Instant::now() < deadline {
        if guest.ui(r#"exists window 1 of process "UserNotificationCenter""#)? == "true" {
            let message = guest
                .ui(r#"tell process "UserNotificationCenter" to get value of every static text of window 1"#)?;
            if message.contains("MCMonadCore") {
                let buttons = guest
                    .ui(r#"tell process "UserNotificationCenter" to get name of every button of window 1"#)?;
                if let Some(name) =
                    buttons.split(", ").find(|s| matches!(*s, "Don’t Allow" | "Deny" | "Cancel"))
                {
                    guest.ui(&format!(
                        r#"tell process "UserNotificationCenter" to click button "{name}" of window 1"#
                    ))?;
                }
            }
        }
        if guest.ui(r#"exists window "Screen & System Audio Recording" of process "System Settings""#)?
            == "true"
        {
            guest.ui(r#"tell process "System Settings" to click button 1 of window "Screen & System Audio Recording""#)?;
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
    }
    Ok(())
}

enum Action {
    FocusNext,
    ViewOne,
    ViewTwo,
    ShiftToOne,
    ShiftToTwo,
}
use Action::*;

impl Guest {
    fn press(&self, action: Action) -> Run<()> {
        self.ui(match action {
            FocusNext => "key code 38 using option down",
            ViewOne => "key code 18 using option down",
            ViewTwo => "key code 19 using option down",
            ShiftToOne => "key code 18 using {option down, shift down}",
            ShiftToTwo => "key code 19 using {option down, shift down}",
        })
        .map(drop)
    }
}

fn desktop(guest: &Guest) -> Run<()> {
    guest.exec("Launching the bundled window manager", &["open", "/Applications/MCMonad.app"])?;
    guest.exec("Opening Terminal", &["open", "-a", "Terminal"])?;
    dismiss_optional(guest)?;
    expect(guest, "Terminal fills the work area", None, &[(Terminal, Full)])?;
    guest.exec("Creating a blank TextEdit document", &["touch", "/tmp/mcmonad-note.txt"])?;
    guest.exec("Opening TextEdit", &["open", "-a", "TextEdit", "/tmp/mcmonad-note.txt"])?;
    let first = [(TextEdit, Left), (Terminal, Wide)];
    expect(guest, "TextEdit tiles beside Terminal", Some(TextEdit), &first)?;
    guest.press(FocusNext)?;
    expect(guest, "focus moves without swapping the tiles", Some(Terminal), &first)?;
    guest.press(ShiftToTwo)?;
    expect(guest, "shifting Terminal parks it", Some(TextEdit), &[(Terminal, Parked), (TextEdit, Full)])?;
    guest.press(ViewTwo)?;
    expect(guest, "workspace 2 reveals Terminal", Some(Terminal), &[(Terminal, Full), (TextEdit, Parked)])?;
    guest.press(ShiftToOne)?;
    expect(guest, "the empty workspace shows neither app", None, &[(Terminal, Parked), (TextEdit, Parked)])?;
    guest.press(ViewOne)?;
    expect(guest, "workspace 1 recovers both tiles", Some(Terminal), &[(Terminal, Left), (TextEdit, Wide)])?;

    guest.exec("Creating a local folder", &["mkdir", "/tmp/mcmonad-folder"])?;
    guest.exec("Opening Finder", &["open", "/tmp/mcmonad-folder"])?;
    expect(
        guest,
        "Finder becomes the middle column",
        Some(Finder),
        &[(Terminal, Left), (Finder, Middle), (TextEdit, Right)],
    )?;
    guest.press(ShiftToTwo)?;
    let pair = [(Terminal, Left), (TextEdit, Wide), (Finder, Parked)];
    expect(guest, "shifting Finder returns the pair", Some(Terminal), &pair)?;
    for (which, path) in [("Swift daemon", CORE), ("Haskell brain", BRAIN)] {
        eprintln!("Restarting {which}");
        let pid = || {
            guest
                .exec("Identifying the bundled process", &["pgrep", "-x", "-f", path])?
                .parse::<std::num::NonZeroU32>()
                .map_err(|_| Failure::Setup("Expected exactly one app process."))
        };
        // A socket pathname and a new PID can both precede registration.
        // The brain logs its screens only after registering the hotkeys
        // and receiving a reply to its subsequent query-windows request.
        let handshakes = || {
            guest
                .exec(
                    "Counting completed startup handshakes",
                    &["grep", "-c", "mcmonad: screens ", "/Users/admin/Library/Logs/mcmonad.log"],
                )?
                .parse::<u32>()
                .map_err(|_| Failure::Setup("Missing the brain's startup count."))
        };
        let started = handshakes()?;
        let old = pid()?;
        guest.exec("Stopping one bundled process", &["pkill", "-TERM", "-x", "-f", path])?;
        wait("the launcher to replace the stopped process", 20, || {
            Ok((pid()? == old).then(|| "the old PID".into()))
        })?;
        wait("the restarted brain and daemon to reconnect", 20, || {
            let count = handshakes()?;
            Ok((count <= started).then(|| format!("no handshake after start {started}")))
        })?;
        guest.press(ViewTwo)?;
        expect(
            guest,
            "workspace 2 still contains only Finder",
            Some(Finder),
            &[(Terminal, Parked), (Finder, Full), (TextEdit, Parked)],
        )?;
        guest.press(ViewOne)?;
        expect(guest, "workspace 1 retains its pair after restart", Some(Terminal), &pair)?;
    }
    Ok(())
}

fn run() -> Run<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let (apps, mut password) = match args.as_slice() {
        [apps] => (apps, None),
        [apps, flag] if flag == "--guest-password-stdin" && !io::stdin().is_terminal() => {
            let mut bytes = Vec::new();
            io::stdin()
                .take(258)
                .read_to_end(&mut bytes)
                .map_err(|e| Failure::Io("Reading fixture input", e))?;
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
            (apps, Some(bytes))
        }
        _ => {
            return Err(Failure::Setup(
                "Usage: rust-script tests/tart/smoke.rs result/Applications [--guest-password-stdin]",
            ))
        }
    };
    with_clone(apps, password.is_none(), |guest| {
        let grant = accessibility(guest, password.as_deref());
        if let Some(mut bytes) = password.take() {
            bytes.fill(0);
        }
        grant?;
        desktop(guest)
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
