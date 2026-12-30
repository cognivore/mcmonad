#!/usr/bin/env rust-script
//! Home Manager verifies the store products before switching, then installs
//! and recompiles in one operation after linking the new configuration.
#[path = "../build_id.rs"]
pub mod build_id;
mod pair;
#[cfg(test)]
mod tests;

use build_id::BuildId;
use std::env;
use std::fmt;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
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
    for name in APPS {
        let mut check = Command::new("/usr/bin/codesign");
        check.args(["--verify", "--deep", "--strict"]);
        if let Some(requirement) = signing.requirement() {
            check.arg(format!("-R={requirement}"));
        }
        run(
            "verify the application, selected signing identity and nested code signatures",
            check.arg(dir.join(name)),
        )?;
    }
    Ok(())
}

fn verify(dir: &Path, signing: Signing) -> Result {
    for name in APPS {
        identify(&dir.join(name), name)?;
    }
    build(dir)?;
    verify_signatures(dir, signing)
}

fn sign(dir: &Path, identity: &str) -> Result {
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
        let app = apps.join(name);
        match app.symlink_metadata() {
            Ok(m) if m.is_dir() => identify(&app, name)?,
            Ok(_) => return Err(Failure::Invalid("Expected a real application directory. Move the conflicting file or symlink aside.")),
            Err(e) if e.kind() == io::ErrorKind::NotFound => complete = false,
            Err(e) => return Err(Failure::Io("inspect the installed application", e)),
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
                eprintln!("The previous apps are in place if installed. Check the signing keychain and configuration before trying again.");
            }
            ExitCode::FAILURE
        }
    }
}
