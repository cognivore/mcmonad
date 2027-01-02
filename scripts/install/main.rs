#!/usr/bin/env rust-script
//! Home Manager verifies the store products before switching, then installs
//! and recompiles in one operation after linking the new configuration.
#[path = "../build_id.rs"]
pub mod build_id;
mod pair;
#[path = "../staging.rs"]
pub mod staging;
#[cfg(test)]
mod tests;

use build_id::BuildId;
use staging::{sign, Failure, Result, Step, APP, APPS, CORE};
use std::env;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

const REGISTER: &str = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister";

fn run(op: &'static str, cmd: &mut Command) -> Result {
    let status = cmd.stdin(Stdio::null()).status().step(op)?;
    if !status.success() {
        return Err(Failure::Tool(op, status));
    }
    Ok(())
}

fn identify(app: &Path) -> Result {
    let expected = match app.file_name().and_then(|name| name.to_str()) {
        Some(APP) => "com.mcmonad.app",
        Some(CORE) => "com.mcmonad.core",
        _ => return Err(Failure::Invalid("Unexpected McMonad application name.")),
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

fn build(dir: &Path) -> Result<Option<BuildId>> {
    BuildId::pair(
        &dir.join(APP).join("Contents"),
        &dir.join(CORE).join("Contents"),
    )
    .step("match the launcher and core build identifiers")
}

#[derive(Clone, Copy)]
enum Signing<'a> {
    Original,
    Local { identity: &'a str, build: BuildId },
}

impl<'a> Signing<'a> {
    fn select(identity: &'a str, build: BuildId) -> Result<Self> {
        if !identity.is_empty() {
            if identity.contains(['"', '\\']) || identity.chars().any(char::is_control) {
                return Err(Failure::Invalid("Use the signing certificate fingerprint for an identity containing quotes, backslashes or control characters."));
            }
            return Ok(Self::Local { identity, build });
        }
        let available = Command::new("/usr/bin/security")
            .args(["find-certificate", "-c", "MCMonad"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .step("look for a local MCMonad certificate")?;
        Ok(if available.success() {
            Self::Local {
                identity: "MCMonad",
                build,
            }
        } else {
            Self::Original
        })
    }

    // An equal build marker alone does not authenticate a locally signed app.
    fn requirement(self) -> Option<String> {
        match self {
            Self::Original | Self::Local { identity: "-", .. } => None,
            Self::Local { identity, .. }
                if identity.len() == 40 && identity.bytes().all(|b| b.is_ascii_hexdigit()) =>
            {
                Some(format!(r#"certificate leaf = H"{identity}""#))
            }
            Self::Local { identity, .. } => {
                Some(format!(r#"certificate leaf[subject.CN] = *"{identity}"*"#))
            }
        }
    }
}

fn verify_signatures(dir: &Path, signing: Signing) -> Result {
    staging::verify(
        &staging::applications(dir),
        signing.requirement().as_deref(),
        "verify the application, selected signing identity and nested code signatures",
    )
}

fn verify(dir: &Path, signing: Signing) -> Result {
    for name in APPS {
        identify(&dir.join(name))?;
    }
    build(dir)?;
    verify_signatures(dir, signing)
}

fn prepare(source: &Path, stage: &Path, signing: Signing) -> Result {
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
    if let Signing::Local { identity, build } = signing {
        for name in APPS {
            build
                .write(&stage.join(name).join("Contents"))
                .step("record the locally signed build")?;
        }
        sign(stage, identity)?;
    }
    verify(stage, signing)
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

fn reusable(apps: &Path, expected: Option<BuildId>, signing: Signing) -> Result<bool> {
    let mut complete = true;
    for name in APPS {
        if pair::destination(&apps.join(name))?.is_none() {
            complete = false;
        }
    }
    if !complete || expected.is_none() {
        return Ok(false);
    }
    match build(apps).and_then(|found| {
        if found != expected {
            return Ok(false);
        }
        verify_signatures(apps, signing)?;
        Ok(true)
    }) {
        Ok(reuse) => Ok(reuse),
        Err(e) => {
            eprintln!("The installed McMonad pair needs repair. {e} Staging fresh copies.");
            Ok(false)
        }
    }
}

fn deploy(home: &Path, source: &Path, signing: Signing, policy: Policy) -> Result<pair::Outcome> {
    let apps = home.join("Applications");
    let original = build(source)?;
    let expected = match signing {
        Signing::Original => original,
        Signing::Local { build, .. } => Some(build),
    };
    pair::install(
        &apps,
        || reusable(&apps, expected, signing),
        |stage| prepare(source, stage, signing),
        || recompile(home, &apps, policy),
    )
}

fn activate() -> Result {
    let args = env::args_os().skip(1).collect::<Vec<_>>();
    let [verb, source, identity, generation] = args.as_slice() else {
        return Err(Failure::Invalid("Pass check, fail or fallback followed by the applications directory, signing identity and generation ID."));
    };
    let source = Path::new(source);
    let generation =
        BuildId::parse(generation.as_bytes()).step("read the Home Manager generation ID")?;
    let identity = identity.to_str().ok_or(Failure::Invalid(
        "The signing identity must be a UTF-8 name or certificate fingerprint.",
    ))?;
    let policy = match verb.to_str() {
        Some("check") => return verify(source, Signing::Original),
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
    let signing = Signing::select(identity, generation)?;
    if deploy(&home, source, signing, policy)? == pair::Outcome::Reused {
        eprintln!(
            "McMonad verified both installed apps and kept their running executables in place."
        );
        return Ok(());
    }
    let apps = home.join("Applications");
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
                eprintln!("No new pair was installed. Check the current applications, signing identity and configuration before retrying.");
            }
            ExitCode::FAILURE
        }
    }
}
