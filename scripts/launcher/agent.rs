//! Install or remove the per-user launchd job. Finder opens never
//! duplicate a copy already managed by Home Manager.
use super::{darwin, date, private_file, App, AGENT, LAUNCHER_LOG};
use std::ffi::OsStr;
use std::fs;
use std::io::{self, Write};
use std::path::Path;
use std::process::{Command, ExitStatus, Stdio};

fn xml(path: &Path) -> io::Result<String> {
    let text = path
        .to_str()
        .filter(|s| s.chars().all(|c| !c.is_control()))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "launchd needs a valid XML path"))?;
    Ok(text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;"))
}

fn plist(launcher: &Path, log: &Path) -> io::Result<String> {
    let launcher = xml(launcher)?;
    let log = xml(log)?;
    Ok(format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>Label</key><string>{AGENT}</string>
    <key>ProgramArguments</key>
    <array><string>{launcher}</string><string>--daemon</string></array>
    <key>KeepAlive</key><true/>
    <key>RunAtLoad</key><true/>
    <key>StandardOutPath</key><string>{log}</string>
    <key>StandardErrorPath</key><string>{log}</string>
</dict></plist>
"#
    ))
}

fn check(action: &str, status: ExitStatus) -> io::Result<()> {
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other(format!("launchctl {action} returned {status}")))
    }
}

impl App {
    pub(super) fn run(&self, mode: Option<&OsStr>) -> io::Result<()> {
        let library = self.home.join("Library");
        let agents = library.join("LaunchAgents");
        let file = agents.join(format!("{AGENT}.plist"));
        let logs = library.join("Logs");
        let domain = format!("gui/{}", darwin::uid());
        let target = format!("{domain}/{AGENT}");
        let loaded = |label: &str| -> io::Result<bool> {
            let status = Command::new(&self.launchctl)
                .arg("print")
                .arg(format!("{domain}/{label}"))
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()?;
            // 113 (service absent) and ESRCH are expected on a first install.
            match status.code() {
                Some(3 | 113) => Ok(false),
                _ => check("print", status).map(|_| true),
            }
        };
        let bootout =
            || check("bootout", Command::new(&self.launchctl).arg("bootout").arg(&target).status()?);
        const MANAGED: &str = "org.nix-community.home.mcmonad";
        match mode.unwrap_or_default().to_str() {
            Some("--daemon") => {
                fs::create_dir_all(&logs)?;
                return self.daemon(&logs);
            }
            Some("--install") if loaded(MANAGED)? => {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "Home Manager already runs McMonad. Disable its service before installing a separate login agent.",
                ));
            }
            Some("--install") => (),
            Some("--uninstall") => {
                if loaded(AGENT)? {
                    bootout()?;
                }
                if file.try_exists()? {
                    fs::remove_file(file)?;
                }
                log!("Removed launchd agent");
                return Ok(());
            }
            Some(s) if s.is_empty() || s.starts_with("-psn_") => {
                // An existing plist can outlive a failed bootstrap. A Finder
                // open is complete only when launchd has a job for this user.
                if loaded(AGENT)? || loaded(MANAGED)? {
                    return Ok(());
                }
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Use --daemon, --install, --uninstall or no argument",
                ))
            }
        };
        fs::create_dir_all(&logs)?;
        fs::create_dir_all(&agents)?;
        let text = plist(&self.contents.join("MacOS/mcmonad-launcher"), &logs.join(LAUNCHER_LOG))?;
        let temp = file.with_extension(format!("{}.tmp", std::process::id()));
        let mut writer = private_file().write(true).create_new(true).open(&temp)?;
        if let Err(e) = writer.write_all(text.as_bytes()).and_then(|_| fs::rename(&temp, &file)) {
            if let Err(cleanup) = fs::remove_file(temp) {
                log!("Could not remove the unfinished launch agent. {cleanup}");
            }
            return Err(e);
        }
        if loaded(AGENT)? {
            bootout()?;
        }
        let status = Command::new(&self.launchctl).arg("bootstrap").arg(domain).arg(file).status()?;
        check("bootstrap", status)?;
        log!("Installed and loaded launchd agent");
        Ok(())
    }
}
