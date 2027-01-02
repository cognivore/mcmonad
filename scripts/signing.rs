//! Keep operation names and native causes, never signing arguments or raw diagnostics.
use super::{Failure, Result};
use std::io;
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
