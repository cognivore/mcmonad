#!/usr/bin/env rust-script
//! Sign an exclusively owned, writable staging copy of the two Nix-built
//! applications. Discard it on any error. This never installs or publishes.
#[path = "../build_id.rs"]
pub mod build_id;
#[cfg(test)]
mod tests;

use build_id::BuildId;
use std::env;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, ExitStatus};

const USAGE: &str = "Use --first-signed-release or --previous MCMonadCore.app for distribution. For a local test use --proof [--previous MCMonadCore.app]. Pass --identity <certificate SHA-1 or full name> <writable directory containing both staged apps>.";
const DISTRIBUTION: &str = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists";
const DEVELOPMENT: &str =
    r#"anchor apple generic and certificate leaf[subject.CN] = "Apple Development:"*"#;
const APP: &str = r#"identifier "com.mcmonad.app""#;
const CORE: &str = r#"identifier "com.mcmonad.core""#;
const CODESIGN: &str = "/usr/bin/codesign";

#[derive(Debug)]
enum Failure {
    Invalid(&'static str),
    Io(&'static str, io::Error),
    Rejected(&'static str, ExitStatus, &'static str),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Invalid(message) => f.write_str(message),
            Self::Io(step, cause) => write!(f, "Could not {step}. {cause}"),
            Self::Rejected(step, status, why) => {
                write!(f, "Could not {step}. codesign returned {status}. {why}")
            }
        }
    }
}

type Result<T = ()> = std::result::Result<T, Failure>;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Distribution,
    Proof,
}

struct Signer {
    selector: String,
    mode: Mode,
    requirement: String,
}

struct Job {
    signer: Signer,
    previous: Option<PathBuf>,
    stage: PathBuf,
}

fn parse(mut args: impl Iterator<Item = OsString>) -> Result<Job> {
    const BAD_ARGS: Failure = Failure::Invalid(USAGE);
    let (mut mode, mut previous, mut identity, mut stage) = (Mode::Distribution, None, None, None);
    let mut first = false;
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--first-signed-release") if !first => first = true,
            Some("--proof") if mode == Mode::Distribution => mode = Mode::Proof,
            Some("--previous") if previous.is_none() => {
                previous = Some(PathBuf::from(args.next().ok_or(BAD_ARGS)?))
            }
            Some("--identity") if identity.is_none() => {
                identity = Some(
                    args.next()
                        .and_then(|s| s.into_string().ok())
                        .ok_or(BAD_ARGS)?,
                )
            }
            Some(option) if option.starts_with('-') => return Err(BAD_ARGS),
            _ if stage.is_none() && !arg.is_empty() => stage = Some(PathBuf::from(arg)),
            _ => return Err(BAD_ARGS),
        }
    }
    if first && (mode == Mode::Proof || previous.is_some())
        || !first && mode == Mode::Distribution && previous.is_none()
    {
        return Err(BAD_ARGS);
    }
    let selector = identity.ok_or(BAD_ARGS)?;
    let stage = stage.ok_or(BAD_ARGS)?;
    let class = match mode {
        Mode::Distribution => DISTRIBUTION.to_owned(),
        Mode::Proof => format!("({DISTRIBUTION}) or ({DEVELOPMENT})"),
    };
    let named = |prefix| {
        selector
            .strip_prefix(prefix)
            .is_some_and(|name| !name.trim().is_empty())
    };
    let requirement = if selector.len() == 40 && selector.bytes().all(|b| b.is_ascii_hexdigit()) {
        format!(r#"({class}) and certificate leaf = H"{selector}""#)
    } else if (named("Developer ID Application: ")
        || mode == Mode::Proof && named("Apple Development: "))
        && !selector.contains(['"', '\\'])
        && !selector.chars().any(char::is_control)
    {
        format!(r#"({class}) and certificate leaf[subject.CN] = "{selector}""#)
    } else {
        return Err(Failure::Invalid("Choose a Developer ID Application certificate by fingerprint or full name. Apple Development is allowed only for --proof."));
    };
    Ok(Job {
        signer: Signer {
            selector,
            mode,
            requirement,
        },
        previous,
        stage,
    })
}

// A failed keychain lookup can echo its arguments. Keep the status and the
// reason, without publishing a certificate subject, fingerprint or path.
fn reason(stderr: &[u8]) -> &'static str {
    let text = String::from_utf8_lossy(stderr);
    [
        "no identity found",
        "ambiguous",
        "User interaction is not allowed",
        "errSecInternalComponent",
        "unable to build chain to self-signed root",
        "The timestamp service is not available",
        "code failed to satisfy specified code requirement(s)",
        "a sealed resource is missing or invalid",
        "code object is not signed at all",
        "invalid signature",
        "Permission denied",
    ]
    .into_iter()
    .find(|msg| text.contains(msg))
    .unwrap_or("No recognized diagnostic. Check the selected identity and the staged code.")
}

fn run(step: &'static str, cmd: &mut Command) -> Result<Vec<u8>> {
    let output = cmd.output().map_err(|e| Failure::Io(step, e))?;
    if !output.status.success() {
        return Err(Failure::Rejected(
            step,
            output.status,
            reason(&output.stderr),
        ));
    }
    Ok(output.stdout)
}

fn verify(paths: &[PathBuf], requirement: &str, step: &'static str) -> Result {
    run(
        step,
        Command::new(CODESIGN)
            .args(["--verify", "--strict", "--deep", "--all-architectures"])
            .arg(format!("-R={requirement}"))
            .args(paths),
    )?;
    Ok(())
}

fn previous_requirement(path: &Path, core: &Path) -> Result<String> {
    let old = path
        .canonicalize()
        .map_err(|e| Failure::Io("locate the previous core", e))?;
    if old == core {
        return Err(Failure::Invalid(
            "The previous core must be a separate copy of the earlier release.",
        ));
    }
    verify(
        std::slice::from_ref(&old),
        CORE,
        "verify the previous core and its bundle identity",
    )?;
    let text = run(
        "read the earlier designated requirement",
        Command::new(CODESIGN).arg("-dr-").arg(old),
    )?;
    let invalid = || {
        Failure::Invalid("The earlier signature has no readable designated requirement. Supply a signed prior release.")
    };
    let text = std::str::from_utf8(&text).map_err(|_| invalid())?;
    text.lines()
        .find_map(|line| line.trim_start_matches("# ").strip_prefix("designated => "))
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned)
        .ok_or_else(invalid)
}

// GHC's bin and topdir trees contain native code outside the standard
// bundle locations. Exclude static objects, archives, scripts and aliases.
fn image(path: &Path) -> io::Result<bool> {
    let mut header = [0u8; 16];
    match File::open(path)?.read_exact(&mut header) {
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(false),
        result => result?,
    }
    let kind = [header[12], header[13], header[14], header[15]];
    Ok(match header[..4] {
        [0xce | 0xcf, 0xfa, 0xed, 0xfe] => matches!(u32::from_le_bytes(kind), 2 | 6 | 8),
        [0xfe, 0xed, 0xfa, 0xce | 0xcf] => matches!(u32::from_be_bytes(kind), 2 | 6 | 8),
        [0xca, 0xfe, 0xba, 0xbe | 0xbf] => true,
        _ => false,
    })
}

fn collect(root: &Path, dir: &Path, nested: &mut Vec<PathBuf>) -> io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_symlink() {
            if !path.canonicalize()?.starts_with(root) {
                return Err(io::Error::other(
                    "A code alias points outside the staged application.",
                ));
            }
        } else if kind.is_dir() {
            collect(root, &path, nested)?;
            if path.extension().is_some_and(|s| s == "app") {
                nested.push(path);
            }
        } else if kind.is_file()
            && ![
                "MCMonad.app/Contents/MacOS/mcmonad-launcher",
                "MCMonadCore.app/Contents/MacOS/mcmonad-core",
                "MCMonadLinks.app/Contents/MacOS/mcmonad-links",
            ]
            .iter()
            .any(|p| path.ends_with(p))
            && image(&path)?
        {
            nested.push(path);
        }
    }
    Ok(())
}

impl Signer {
    fn command(&self, core: bool) -> Command {
        let mut cmd = Command::new(CODESIGN);
        cmd.args(["--force", "--options", "runtime", "--sign", &self.selector])
            .arg(match self.mode {
                Mode::Distribution => "--timestamp",
                Mode::Proof => "--timestamp=none",
            });
        if core {
            cmd.arg("--preserve-metadata=entitlements");
        }
        cmd
    }

    fn sign(&self, paths: &[PathBuf], core: bool) -> Result {
        run(
            "sign the staged code with the selected identity",
            self.command(core).args(paths),
        )?;
        Ok(())
    }
}

fn release(job: Job) -> Result<BuildId> {
    let stage = job
        .stage
        .canonicalize()
        .map_err(|e| Failure::Io("locate the staged applications", e))?;
    if stage == Path::new("/Applications")
        || stage.starts_with("/nix/store")
        || env::var_os("HOME").is_some_and(|home| stage == PathBuf::from(home).join("Applications"))
    {
        return Err(Failure::Invalid(
            "Make a private writable copy of the release before signing it.",
        ));
    }
    let app = stage.join("MCMonad.app");
    let core = stage.join("MCMonadCore.app");
    // pkgbuild includes everything under this root. Never sign a pair in
    // an Applications folder that would also package unrelated files.
    let entries = fs::read_dir(&stage).map_err(|e| Failure::Io("inspect the package root", e))?;
    for entry in entries {
        let path = entry
            .map_err(|e| Failure::Io("read a package entry", e))?
            .path();
        if path != app && path != core {
            return Err(Failure::Invalid("The package root must contain only MCMonad.app and MCMonadCore.app. Stage both in an empty directory."));
        }
    }
    let mut nested = Vec::new();
    for (bundle, id) in [(&app, APP), (&core, CORE)] {
        if bundle.is_symlink() {
            return Err(Failure::Invalid("The staged applications must be real directories. Copy both bundles into a private directory."));
        }
        verify(
            std::slice::from_ref(bundle),
            id,
            "verify the original app signature and identifier",
        )?;
        collect(bundle, bundle, &mut nested)
            .map_err(|e| Failure::Io("inspect the staged native code", e))?;
    }
    let pair = || {
        BuildId::pair(&app.join("Contents"), &core.join("Contents"))
            .map_err(|e| Failure::Io("match the signed build identifiers", e))?
            .ok_or(Failure::Invalid(
                "Both apps need a sealed build identifier. Rebuild them together.",
            ))
    };
    let build = pair()?;
    let prior = job
        .previous
        .as_deref()
        .map(|path| previous_requirement(path, &core))
        .transpose()?;
    let permissions = || {
        run(
            "read the core's signed entitlements",
            Command::new(CODESIGN)
                .args(["-d", "--entitlements", "-", "--xml"])
                .arg(&core),
        )
    };
    let original = permissions()?;
    let signer = job.signer;
    for chunk in nested.chunks(64) {
        signer.sign(chunk, false)?;
        verify(
            chunk,
            &signer.requirement,
            "verify each native helper, compiler and library against the selected certificate",
        )?;
    }
    for (bundle, id) in [(&core, CORE), (&app, APP)] {
        let target = std::slice::from_ref(bundle);
        signer.sign(target, bundle == &core)?;
        verify(
            target,
            &format!("({}) and {id}", signer.requirement),
            "verify the sealed application and selected certificate",
        )?;
    }
    if original != permissions()? || pair()? != build {
        return Err(Failure::Invalid(
            "Signing changed the core's entitlements or the build identifiers. Discard this stage.",
        ));
    }
    if let Some(required) = prior {
        verify(
            &[core],
            &required,
            "match the previous core's designated requirement for upgrades",
        )?;
    }
    Ok(build)
}

fn main() -> ExitCode {
    let result = parse(env::args_os().skip(1)).and_then(|job| {
        let mode = job.signer.mode;
        release(job).map(|build| (mode, build))
    });
    match result {
        Ok((mode, build)) => {
            match mode {
                Mode::Distribution => println!("Signed and verified build {build}. Notarization remains a separate step."),
                Mode::Proof => println!("Verified local proof build {build}. It has no secure timestamp and must stay local."),
            }
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("Release signing failed. Discard any partially signed staging copy and retry from a clean build. {error}");
            ExitCode::FAILURE
        }
    }
}
