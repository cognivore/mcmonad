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
            let links = helpers
                .filter(|_| !args.is_empty() && args.iter().all(|s| web(s)))
                .map(|p| p.join("MCMonadLinks.app/Contents/MacOS/mcmonad-links"))
                .filter(|p| p.metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0));
            if let Some(path) = links {
                let mut cmd = Command::new(path);
                cmd.arg("open");
                cmd
            } else {
                Command::new("/usr/bin/open")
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

fn main() -> ExitCode {
    let mut args = env::args_os();
    let exe = args.next().unwrap_or_default();
    let name = Path::new(&exe).file_name().unwrap_or_default();
    let home = env::var_os("HOME").map(PathBuf::from);
    let error = match select(name, home, &args.collect::<Vec<_>>()) {
        Ok(mut cmd) => cmd.exec(),
        Err(e) => e,
    };
    eprintln!("Could not run the requested command. Check the McMonad installation. {error}");
    ExitCode::FAILURE
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_runnable_handler_receives_an_all_web_request() {
        use std::fs;
        use std::os::unix::fs::DirBuilderExt;

        let root = env::temp_dir().join(format!("mcmonad open {}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        let path = root.join("Applications/MCMonadCore.app/Contents/Helpers/MCMonadLinks.app/Contents/MacOS/mcmonad-links");
        let args = [OsString::from("https://example.test/one"), OsString::from("http://example.test/two")];
        let open = |urls: &[OsString]| select(OsStr::new("open"), Some(root.clone()), urls).unwrap();
        assert_eq!(open(&args).get_program(), "/usr/bin/open");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "").unwrap();
        assert_eq!(open(&args).get_program(), "/usr/bin/open");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        let chosen = open(&args);
        assert_eq!(chosen.get_program(), path);
        assert!(chosen.get_args().eq(std::iter::once(OsStr::new("open")).chain(args.iter().map(OsString::as_os_str))));
        let mixed = [args[0].clone(), OsString::from("notes")];
        assert_eq!(open(&mixed).get_program(), "/usr/bin/open");
        assert!(open(&mixed).get_args().eq(mixed.iter()));
        fs::remove_dir_all(&root).unwrap();
    }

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
