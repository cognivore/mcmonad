#!/usr/bin/env rust-script
//! Run from the checkout. Try the same compiler and libraries a standalone user gets.
pub mod build_id;

use std::env;
use std::fs::{self, DirBuilder};
use std::io;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, ExitStatus, Stdio};

enum Failure {
    Usage,
    File(&'static str, io::Error),
    Tool(&'static str, ExitStatus),
    Invalid(&'static str),
    Cleanup(Box<Failure>, io::Error),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Usage => {
                f.write_str("From the checkout, pass [--minimal] and the directory containing both McMonad apps.")
            }
            Self::File(step, cause) => write!(f, "Could not {step}. {cause}"),
            Self::Tool(step, status) => {
                write!(f, "Could not {step}. The command returned {status}.")
            }
            Self::Invalid(message) => f.write_str(message),
            Self::Cleanup(primary, cause) => write!(
                f,
                "{primary} Removing the test directory also failed. {cause}"
            ),
        }
    }
}

type Check<T = ()> = Result<T, Failure>;

fn run(step: &'static str, command: &mut Command) -> Check<Vec<u8>> {
    let output = command
        .env_remove("SDKROOT")
        .env_remove("DEVELOPER_DIR")
        .env_remove("GHC_PACKAGE_PATH")
        .env_remove("GHC_ENVIRONMENT")
        .stderr(Stdio::inherit())
        .output()
        .map_err(|cause| Failure::File(step, cause))?;
    if !output.status.success() {
        return Err(Failure::Tool(step, output.status));
    }
    Ok(output.stdout)
}

fn check_version(program: &Path, stamp: u32) -> Check {
    let response = run(
        "read the compiled configuration's protocol version",
        Command::new(program).arg("--protocol-version"),
    )?;
    if std::str::from_utf8(&response)
        .ok()
        .and_then(|s| s.trim().parse().ok())
        != Some(stamp)
    {
        return Err(Failure::Invalid("The compiled configuration and the launcher's protocol stamp disagree. The launcher would discard the user's configuration."));
    }
    Ok(())
}

#[derive(Clone, Copy, PartialEq)]
enum Profile {
    Minimal,
    Desktop,
}

fn verify(apps: &Path, work: &Path, profile: Profile) -> Check {
    let app = apps.join("MCMonad.app/Contents");
    let core = apps.join("MCMonadCore.app");
    let bin = app.join("MacOS");
    for file in [
        bin.join("mcmonad-launcher"),
        core.join("Contents/MacOS/mcmonad-core"),
    ] {
        if !file.is_file() {
            return Err(Failure::Invalid("A launcher or daemon is missing. Ship MCMonad.app and MCMonadCore.app side by side."));
        }
    }
    for bundle in [&core, &apps.join("MCMonad.app")] {
        run(
            "verify the signed application and nested executables",
            Command::new("/usr/bin/codesign")
                .args(["--verify", "--strict", "--deep"])
                .arg(bundle),
        )?;
    }
    build_id::BuildId::pair(&app, &core.join("Contents"))
        .map_err(|e| Failure::File("match both app builds", e))?
        .ok_or(Failure::Invalid("Neither app carries a build identifier. Rebuild the release pair."))?;
    if app.join("Resources/minimal").is_file() != (profile == Profile::Minimal) {
        return Err(Failure::Invalid("The supervisor marker and requested build profile differ. Verify the intended pair of apps."));
    }

    let stamp = fs::read_to_string(app.join("Resources/protocol-version"))
        .map_err(|e| Failure::File("read the launcher protocol stamp", e))?
        .trim()
        .parse::<u32>()
        .map_err(|_| {
            Failure::Invalid(
                "The launcher needs a numeric protocol stamp to select a configuration.",
            )
        })?;
    check_version(&bin.join("mcmonad"), stamp)?;
    let desktop = profile == Profile::Desktop;
    for item in [
        app.join("GHC"),
        bin.join("mcmonad-ghc"),
        bin.join("mcmonadctl"),
        app.join("Resources/mcmonad-core.entitlements"),
        core.join("Contents/Helpers"),
        core.join("Contents/Library/LaunchDaemons"),
    ] {
        if item
            .try_exists()
            .map_err(|e| Failure::File("inspect the bundle profile", e))?
            != desktop
        {
            return Err(Failure::Invalid("The compiler or helper layout does not match the requested profile. Rebuild the pair together."));
        }
    }
    let plist = fs::read_to_string(core.join("Contents/Info.plist"))
        .map_err(|e| Failure::File("read the daemon's Info.plist", e))?;
    for key in [
        "NSMicrophoneUsageDescription",
        "NSSpeechRecognitionUsageDescription",
    ] {
        if plist.contains(key) != desktop {
            return Err(Failure::Invalid(
                "The requested profile and the daemon's voice permissions disagree.",
            ));
        }
    }
    if !desktop {
        let links = run(
            "inspect the minimal daemon",
            Command::new("/usr/bin/otool")
                .arg("-L")
                .arg(core.join("Contents/MacOS/mcmonad-core")),
        )?;
        let deps = String::from_utf8_lossy(&links);
        for framework in ["Speech", "AVFoundation", "ScreenCaptureKit", "Vision"] {
            if deps.contains(&format!("/{framework}.framework/")) {
                return Err(Failure::Invalid("The minimal daemon depends directly on an optional voice or capture framework."));
            }
        }
        println!("PASS signed minimal pair, protocol {stamp}, no compiler, desktop helpers or voice and capture dependencies.");
        return Ok(());
    }
    for helper in [
        "awake",
        "awake-guard",
        "MCMonadLinks.app/Contents/MacOS/mcmonad-links",
    ] {
        if !core.join("Contents/Helpers").join(helper).is_file() {
            return Err(Failure::Invalid(
                "The desktop app is missing a required helper. Rebuild the full package.",
            ));
        }
    }
    let db = app.join("GHC/topdir/package.conf.d");
    let configs =
        fs::read_dir(db).map_err(|e| Failure::File("open the bundled GHC database", e))?;
    let mut packages = 0;
    for entry in configs {
        let path = entry
            .map_err(|e| Failure::File("list the GHC database", e))?
            .path();
        if path.extension().is_some_and(|ext| ext == "conf") {
            let conf = fs::read_to_string(path)
                .map_err(|e| Failure::File("read a bundled GHC package", e))?;
            if conf.contains("/nix/store/") {
                return Err(Failure::Invalid(
                    "A bundled GHC package still needs the build machine's Nix store.",
                ));
            }
            packages += 1;
        }
    }
    if packages == 0 {
        return Err(Failure::Invalid(
            "The compiler has no registered packages. A standalone config cannot import MCMonad.",
        ));
    }

    for name in ["cognivore", "sway", "advanced", "reload"] {
        let source = PathBuf::from("example-configs")
            .join(format!("{name}.hs"))
            .canonicalize()
            .map_err(|e| Failure::File("locate the example configuration in this checkout", e))?;
        let program = work.join(name);
        // Clear the implicit import path. On a case-insensitive filesystem,
        // mcmonad.hs in the working directory otherwise shadows MCMonad.
        run(
            "compile an example with the bundled mcmonad-ghc",
            Command::new(bin.join("mcmonad-ghc"))
                .current_dir(work)
                .args([
                    "--make",
                    "-i",
                    "-fforce-recomp",
                    "-no-user-package-db",
                    "-package-env",
                    "-",
                    "-v0",
                    "-outputdir",
                ])
                .arg(work)
                .arg(source)
                .arg("-o")
                .arg(&program),
        )?;
        let deps = run(
            "inspect the recompiled program's dylibs",
            Command::new("/usr/bin/otool").arg("-L").arg(&program),
        )?;
        if String::from_utf8_lossy(&deps)
            .lines()
            .skip(1)
            .any(|line| line.contains("/nix/store/"))
        {
            return Err(Failure::Invalid(
                "A compiled configuration still loads libraries from the Nix store.",
            ));
        }
        check_version(&program, stamp)?;
        println!("PASS {name}.hs with the bundled compiler and protocol {stamp}");
    }
    println!("PASS both apps and {packages} relocated GHC packages");
    Ok(())
}

fn check() -> Check {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let (profile, path) = match args.as_slice() {
        [path] => (Profile::Desktop, path),
        [flag, path] if flag == "--minimal" => (Profile::Minimal, path),
        _ => return Err(Failure::Usage),
    };
    let apps = Path::new(path)
        .canonicalize()
        .map_err(|e| Failure::File("locate the built apps", e))?;
    let work = env::temp_dir().join(format!("mcmonad-verify-{}", std::process::id()));
    DirBuilder::new()
        .mode(0o700)
        .create(&work)
        .map_err(|e| Failure::File("create an isolated compilation directory", e))?;
    match (verify(&apps, &work, profile), fs::remove_dir_all(work)) {
        (result, Ok(())) => result,
        (Ok(()), Err(e)) => Err(Failure::File(
            "remove the test directory after successful checks",
            e,
        )),
        (Err(primary), Err(e)) => Err(Failure::Cleanup(Box::new(primary), e)),
    }
}

fn main() -> ExitCode {
    match check() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Bundle verification failed. {e} Rebuild before distributing these apps.");
            ExitCode::FAILURE
        }
    }
}
