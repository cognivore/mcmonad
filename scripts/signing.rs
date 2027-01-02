//! Keep operation names and native causes, never signing arguments or raw diagnostics.
use super::{Failure, Result};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::Command;

pub(super) const CODESIGN: &str = "/usr/bin/codesign";

pub(super) trait Step<T> {
    fn step(self, op: &'static str) -> Result<T>;
}

impl<T> Step<T> for io::Result<T> {
    fn step(self, op: &'static str) -> Result<T> {
        self.map_err(|e| Failure::Io(op, e))
    }
}

// A failed keychain lookup can echo its arguments. Keep the status and the
// reason, without publishing a certificate subject, fingerprint or path.
pub(super) fn reason(stderr: &[u8]) -> &'static str {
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
        "bundle format unrecognized, invalid, or unsuitable",
        "invalid signature",
        "Permission denied",
    ]
    .into_iter()
    .find(|msg| text.contains(msg))
    .unwrap_or("No recognized diagnostic. Check the selected identity and the staged code.")
}

pub(super) fn codesign(step: &'static str, cmd: &mut Command) -> Result<Vec<u8>> {
    let output = cmd.output().step(step)?;
    if output.status.success() {
        Ok(output.stdout)
    } else {
        let cause = reason(&output.stderr);
        Err(Failure::Rejected(step, output.status, cause))
    }
}

// The same deep verification protects both apps, including every architecture.
// Local ad-hoc builds can omit the certificate requirement.
pub(super) fn verify(paths: &[PathBuf], requirement: Option<&str>, step: &'static str) -> Result {
    codesign(
        step,
        Command::new(CODESIGN)
            .args(["--verify", "--strict", "--deep", "--all-architectures"])
            .args(requirement.map(|value| format!("-R={value}")))
            .args(paths),
    )
    .map(drop)
}

// Resolve aliases against each real bundle, even if a parent of the
// staging directory is a symlink. Finish discovery before modifying code.
pub(super) fn nested(bundles: &[&Path]) -> io::Result<Vec<PathBuf>> {
    let mut code = Vec::new();
    for bundle in bundles {
        if !bundle.symlink_metadata()?.is_dir() {
            return Err(io::Error::other(
                "Only a real staged application directory can be signed.",
            ));
        }
        let root = bundle.canonicalize()?;
        collect(&root, &root, &mut code)?;
    }
    Ok(code)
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
