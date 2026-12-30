#!/usr/bin/env rust-script
//! Home Manager verifies the store products before switching, then installs
//! and recompiles in one operation after linking the new configuration.
mod pair;
#[cfg(test)]
mod tests;

use std::env;
use std::ffi::OsStr;
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, ExitStatus, Stdio};

const APP: &str = "MCMonad.app";
const CORE: &str = "MCMonadCore.app";
const APPS: [&str; 2] = [APP, CORE];
const REGISTER: &str = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister";

type Result<T = ()> = std::result::Result<T, Failure>;

#[derive(Debug)]
enum Failure {
    Invalid(&'static str),
    Io(&'static str, io::Error),
    Tool(&'static str, ExitStatus),
    Cleanup(Box<Failure>, io::Error),
    Rollback(Box<Failure>, PathBuf, Vec<io::Error>),
}

impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Invalid(reason) => f.write_str(reason),
            Self::Io(op, e) => write!(f, "Could not {op}. {e}"),
            Self::Tool(op, code) => write!(f, "Could not {op}. The command returned {code}."),
            Self::Cleanup(primary, e) => write!(
                f,
                "{primary} Removing the staged applications also failed. {e}"
            ),
            Self::Rollback(primary, dir, failures) => {
                write!(f, "{primary} Rolling back the applications also failed.")?;
                for e in failures {
                    write!(f, " {e}")?;
                }
                write!(
                    f,
                    " Keep {} and restore the previous pair before restarting.",
                    dir.display()
                )
            }
        }
    }
}

trait Step<T> {
    fn step(self, op: &'static str) -> Result<T>;
}

impl<T> Step<T> for io::Result<T> {
    fn step(self, op: &'static str) -> Result<T> {
        self.map_err(|e| Failure::Io(op, e))
    }
}

fn run(op: &'static str, cmd: &mut Command) -> Result {
    let status = cmd.stdin(Stdio::null()).status().step(op)?;
    if !status.success() {
        return Err(Failure::Tool(op, status));
    }
    Ok(())
}

fn identify(app: &Path, name: &str) -> Result {
    let expected = if name == APP {
        "com.mcmonad.app"
    } else {
        "com.mcmonad.core"
    };
    let id = Command::new("/usr/bin/plutil")
        .args(["-extract", "CFBundleIdentifier", "raw", "-o", "-"])
        .arg(app.join("Contents/Info.plist"))
        .output()
        .step("read the bundle identifier")?;
    if !id.status.success() {
        return Err(Failure::Tool("identify a McMonad bundle", id.status));
    }
    if id.stdout.strip_suffix(b"\n").unwrap_or(&id.stdout) != expected.as_bytes() {
        return Err(Failure::Invalid("The supplied app has the wrong bundle identifier. Rebuild both McMonad applications together."));
    }
    Ok(())
}

fn verify(dir: &Path) -> Result {
    for name in APPS {
        let app = dir.join(name);
        identify(&app, name)?;
        run(
            "verify the application and nested code signatures",
            Command::new("/usr/bin/codesign")
                .args(["--verify", "--deep", "--strict"])
                .arg(&app),
        )?;
    }
    Ok(())
}

fn sign(dir: &Path, identity: &OsStr) -> Result {
    let app = dir.join(APP);
    let core = dir.join(CORE);
    let contents = app.join("Contents");
    let seal = |path: &Path, entitlements: Option<&Path>| {
        let mut cmd = Command::new("/usr/bin/codesign");
        cmd.args(["--force", "--sign"]).arg(identity);
        if let Some(entitlements) = entitlements {
            cmd.arg("--entitlements").arg(entitlements);
        }
        run(
            "sign the staged McMonad code with the selected keychain identity",
            cmd.arg(path),
        )
    };
    for entry in fs::read_dir(contents.join("Frameworks")).step("find the runtime libraries")? {
        let path = entry.step("inspect a runtime library")?.path();
        if path.extension().is_some_and(|ext| ext == "dylib") {
            seal(&path, None)?;
        }
    }
    for name in ["mcmonad", "mcmonadctl", "mcmonad-ghc"] {
        let executable = contents.join("MacOS").join(name);
        if executable
            .try_exists()
            .step("find an embedded executable")?
        {
            seal(&executable, None)?;
        }
    }
    let helpers = core.join("Contents/Helpers");
    if helpers.try_exists().step("look for desktop helpers")? {
        for name in ["awake", "awake-guard", "later", "MCMonadLinks.app"] {
            let helper = helpers.join(name);
            if helper.try_exists().step("find a desktop helper")? {
                seal(&helper, None)?;
            }
        }
    }
    let entitlements = contents.join("Resources/mcmonad-core.entitlements");
    let permissions = entitlements
        .try_exists()
        .step("find the daemon entitlements")?;
    seal(&core, permissions.then_some(entitlements.as_path()))?;
    seal(&app, None)
}

fn prepare(source: &Path, stage: &Path, identity: &OsStr) -> Result {
    for name in APPS {
        let dest = stage.join(name);
        run(
            "copy a McMonad application",
            Command::new("/usr/bin/ditto")
                .args(["--noextattr", "--noqtn"])
                .arg(source.join(name))
                .arg(&dest),
        )?;
        run(
            "make the staged copy writable",
            Command::new("/bin/chmod").args(["-R", "u+w"]).arg(dest),
        )?;
    }
    if !identity.is_empty() {
        sign(stage, identity)?;
    } else if Command::new("/usr/bin/security")
        .args(["find-certificate", "-c", "MCMonad"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .step("look for a local MCMonad certificate")?
        .success()
    {
        sign(stage, OsStr::new("MCMonad"))?;
    }
    verify(stage)
}

#[derive(PartialEq, Clone, Copy)]
enum Policy {
    Fail,
    Fallback,
}

fn recompile(home: &Path, apps: &Path, policy: Policy) -> Result {
    let contents = apps.join(APP).join("Contents");
    if contents
        .join("Resources/minimal")
        .try_exists()
        .step("read the installed profile")?
    {
        return Ok(());
    }
    let bin = contents.join("MacOS");
    let mut cmd = Command::new(bin.join("mcmonad"));
    cmd.arg("--recompile");
    if policy == Policy::Fallback {
        cmd.arg("--fallback");
    }
    run(
        "build the configured desktop with the installed compiler",
        cmd.env("HOME", home)
            .env("MCMONAD_GHC", bin.join("mcmonad-ghc"))
            .env_remove("SDKROOT")
            .env_remove("DEVELOPER_DIR"),
    )
}

fn activate() -> Result {
    let args = env::args_os().skip(1).collect::<Vec<_>>();
    let [verb, source, identity] = args.as_slice() else {
        return Err(Failure::Invalid("Pass check, fail or fallback followed by the applications directory and signing identity."));
    };
    let source = Path::new(source);
    let policy = match verb.to_str() {
        Some("check") => return verify(source),
        Some("fail") => Policy::Fail,
        Some("fallback") => Policy::Fallback,
        _ => {
            return Err(Failure::Invalid(
                "Unknown compilation policy. Choose fail or fallback.",
            ))
        }
    };
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|dir| dir.is_absolute() && dir.parent().is_some())
        .ok_or(Failure::Invalid(
            "Set HOME to the login user's home directory before activating McMonad.",
        ))?;
    let apps = home.join("Applications");
    pair::install(
        &apps,
        |stage| {
            for name in APPS {
                let previous = apps.join(name);
                if previous.try_exists().step("locate the previous app")? {
                    identify(&previous, name)?;
                }
            }
            prepare(source, stage, identity)
        },
        || recompile(&home, &apps, policy),
    )?;
    if let Err(e) = run(
        "register the daemon with LaunchServices",
        Command::new(REGISTER).arg("-f").arg(apps.join(CORE)),
    ) {
        eprintln!("The apps are installed. {e} Opening the daemon will register it.");
    }
    Ok(())
}

fn main() -> ExitCode {
    match activate() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("McMonad activation stopped. {e}");
            if !matches!(e, Failure::Rollback(..)) {
                eprintln!("The previous apps are in place if installed. Check the signing keychain and configuration before trying again.");
            }
            ExitCode::FAILURE
        }
    }
}
