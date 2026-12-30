#!/usr/bin/env rust-script
//! Keep the caller's PID and arguments for the local URL and awake helpers.
use std::env;
use std::ffi::{OsStr, OsString};
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

fn web(arg: &OsStr) -> bool {
    let bytes = arg.as_encoded_bytes();
    [b"http://".as_slice(), b"https://"]
        .iter()
        .any(|scheme| bytes.starts_with(scheme) && bytes.len() > scheme.len())
}

fn select(name: &OsStr, home: Option<PathBuf>, args: &[OsString]) -> io::Result<Command> {
    let helpers = home
        .filter(|p| p.is_absolute())
        .map(|p| p.join("Applications/MCMonadCore.app/Contents/Helpers"));
    let mut command = match name.to_str() {
        Some("open") => {
            let links = helpers.map(|p| p.join("MCMonadLinks.app/Contents/MacOS/mcmonad-links"));
            match links {
                Some(path)
                    if !args.is_empty()
                        && args.iter().all(|s| web(s))
                        && path
                            .metadata()
                            .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0) =>
                {
                    let mut command = Command::new(path);
                    command.arg("open");
                    command
                }
                _ => Command::new("/usr/bin/open"),
            }
        }
        Some("awake") => {
            let dir = helpers.ok_or_else(|| {
                io::Error::other("Set HOME to the account with MCMonadCore.app installed.")
            })?;
            Command::new(dir.join("awake"))
        }
        _ => return Err(io::Error::other("Use this command as open or awake.")),
    };
    command.args(args);
    Ok(command)
}

fn launch() -> io::Result<()> {
    let mut args = env::args_os();
    let exe = args.next().unwrap_or_default();
    let name = Path::new(&exe).file_name().unwrap_or_default();
    let mut command = select(
        name,
        env::var_os("HOME").map(PathBuf::from),
        &args.collect::<Vec<_>>(),
    )?;
    Err(command.exec())
}

fn main() -> ExitCode {
    match launch() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Could not run the requested command. Check the McMonad installation. {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mixed_or_empty_arguments_keep_the_system_open_command() {
        let app = PathBuf::from("/Users/a b");
        for args in [
            vec![],
            vec!["https://"],
            vec!["-a", "Safari"],
            vec!["https://example.org", "./notes"],
        ] {
            let args: Vec<_> = args.into_iter().map(OsString::from).collect();
            let cmd = select(OsStr::new("open"), Some(app.clone()), &args).unwrap();
            assert_eq!(cmd.get_program(), "/usr/bin/open");
            assert!(cmd.get_args().eq(args.iter()));
        }
        assert!(web(OsStr::new("https://example.org")));
        assert!(web(OsStr::new("http://a")));
        assert!(!web(OsStr::new("https://")));
        assert!(!web(OsStr::new("file:///notes")));
        assert!(select(OsStr::new("awake"), None, &[]).is_err());
        assert_eq!(
            select(OsStr::new("awake"), Some(app), &[])
                .unwrap()
                .get_program(),
            "/Users/a b/Applications/MCMonadCore.app/Contents/Helpers/awake"
        );
    }
}
