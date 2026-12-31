//! Install or remove the per-user launchd job. Finder opens never
//! duplicate a copy already managed by Home Manager.
use super::{append, darwin, date, private_file, reap, App, ShutdownFailures, AGENT, LAUNCHER_LOG};
use std::ffi::OsStr;
use std::fs;
use std::io::{self, Read, Write};
use std::path::Path;
use std::process::{Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

fn xml(path: &Path) -> io::Result<String> {
    let text = path
        .to_str()
        .filter(|s| s.chars().all(|c| !c.is_control()))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "launchd needs a valid XML path"))?;
    Ok(text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;"))
}

// launchd keeps this job across upgrades. Only the daemon compares images.
const WATCHER: &str = "<!-- McMonad watches for upgrades -->";

fn plist(launcher: &Path, log: &Path) -> io::Result<String> {
    let launcher = xml(launcher)?;
    let log = xml(log)?;
    Ok(format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    {WATCHER}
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

fn matches(file: &Path, text: &str) -> io::Result<bool> {
    let file = match private_file().read(true).open(file) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        other => other?,
    };
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "The McMonad launch agent must be a regular plist file",
        ));
    }
    let mut bytes = Vec::new();
    // The first live-upgrade watcher recorded a build ID and two device:inode
    // pairs in its comment. KeepAlive can start a new pair without rewriting it.
    // Ignore only that old receipt. Jobs predating the watcher still migrate.
    let limit = text.len() + 200;
    file.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        return Ok(false);
    }
    if bytes == text.as_bytes() {
        return Ok(true);
    }
    let Some((head, tail)) = text.split_once(WATCHER) else {
        return Ok(false);
    };
    let receipt = std::str::from_utf8(&bytes)
        .ok()
        .and_then(|s| s.strip_prefix(head))
        .and_then(|s| s.strip_suffix(tail))
        .and_then(|s| s.strip_prefix("<!-- Installed McMonad images: "))
        .and_then(|s| s.strip_suffix(" -->"));
    let Some((build, images)) = receipt.and_then(|s| s.split_once(' ')) else {
        return Ok(false);
    };
    let Some((left, right)) = images.split_once(' ') else {
        return Ok(false);
    };
    let image = |s: &str| {
        s.split_once(':').is_some_and(|(dev, ino)| dev.parse::<u64>().is_ok() && ino.parse::<u64>().is_ok())
    };
    Ok((build == "unversioned" || super::build_id::BuildId::parse(build.as_bytes()).is_ok())
        && image(left)
        && image(right))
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
        let edit = || -> io::Result<fs::File> {
            fs::create_dir_all(&logs)?;
            let owner = append(&logs.join(".mcmonad-install.lock"))?;
            owner.try_lock()?;
            Ok(owner)
        };
        let bootout = || {
            let mut ctl = Command::new(&self.launchctl).args(["bootout", "--wait", &target]).spawn()?;
            // The supervisor has five seconds to shut down the running pair.
            // Only the launchctl client may be killed if launchd stalls.
            let status = reap(&mut ctl, Instant::now() + Duration::from_secs(10)).map_err(|e| {
                io::Error::new(
                    e.kind(),
                    ShutdownFailures(vec![("confirm launchctl bootout before replacing the agent", e)]),
                )
            })?;
            check("bootout", status)
        };
        const MANAGED: &str = "org.nix-community.home.mcmonad";
        let finder = match mode.unwrap_or_default().to_str() {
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
            Some("--install") => false,
            Some("--uninstall") => {
                let _owner = edit()?;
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
                if loaded(MANAGED)? {
                    return Ok(());
                }
                true
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Use --daemon, --install, --uninstall or no argument",
                ))
            }
        };
        let (_installed, _) = self.installed()?;
        let _owner = edit()?;
        fs::create_dir_all(&agents)?;
        let text = plist(&self.launcher(), &logs.join(LAUNCHER_LOG))?;
        let active = loaded(AGENT)?;
        // A previous bootstrap might have failed after publishing its plist.
        if finder && active && matches(&file, &text)? {
            return Ok(());
        }
        let temp = file.with_extension(format!("{}.tmp", std::process::id()));
        let mut writer = private_file().write(true).create_new(true).open(&temp)?;
        let mut publish = || {
            writer.write_all(text.as_bytes())?;
            // A failed stop must leave the old receipt for a later retry.
            if active {
                bootout()?;
            }
            fs::rename(&temp, &file)
        };
        if let Err(e) = publish() {
            if let Err(cleanup) = fs::remove_file(temp) {
                log!("Could not remove the unfinished launch agent. {cleanup}");
            }
            return Err(e);
        }
        let status = Command::new(&self.launchctl).arg("bootstrap").arg(domain).arg(file).status()?;
        check("bootstrap", status)?;
        log!("Installed and loaded launchd agent");
        Ok(())
    }
}
