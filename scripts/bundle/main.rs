#!/usr/bin/env rust-script
//! Turn Nix build products into a relocatable pair of macOS applications.
#[path = "../build_id.rs"]
pub mod build_id;
mod ghc;
mod macho;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, ExitStatus};
use std::{env, fs, io};

type Result<T = ()> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Debug)]
struct Failed {
    command: String,
    status: ExitStatus,
    diagnostic: String,
}

impl std::fmt::Display for Failed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{} returned {}. {}",
            self.command, self.status, self.diagnostic
        )
    }
}
impl std::error::Error for Failed {}

// Invocations involve only build artifacts and public tool options.
fn run(cmd: &mut Command) -> Result<String> {
    let out = cmd
        .output()
        .map_err(|e| io::Error::new(e.kind(), format!("Could not start {cmd:?}. {e}")))?;
    if !out.status.success() {
        return Err(Failed {
            command: format!("{cmd:?}"),
            status: out.status,
            diagnostic: format!(
                "{}{}",
                String::from_utf8_lossy(&out.stderr),
                String::from_utf8_lossy(&out.stdout)
            ),
        }
        .into());
    }
    Ok(String::from_utf8(out.stdout)?)
}

fn entries(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = fs::read_dir(dir)
        .map_err(|e| io::Error::new(e.kind(), format!("Could not list {}. {e}", dir.display())))?
        .map(|e| e.map(|entry| entry.path()))
        .collect::<io::Result<Vec<_>>>()?;
    paths.sort();
    Ok(paths)
}

fn name(path: &Path) -> Result<&str> {
    path.file_name().and_then(|s| s.to_str()).ok_or_else(|| {
        format!(
            "Expected a named UTF-8 build artifact at {}",
            path.display()
        )
        .into()
    })
}

// Dereference Nix's symlink farms. Every copied file must be writable by
// the builder until relocation, signing and verification have finished.
fn copy(source: &Path, dest: &Path) -> Result {
    if source.is_dir() {
        fs::create_dir_all(dest)?;
        for child in entries(source)? {
            copy(&child, &dest.join(name(&child)?))?;
        }
    } else {
        fs::copy(source, dest).map_err(|e| {
            io::Error::new(
                e.kind(),
                format!(
                    "Could not install {} as {}. {e}",
                    source.display(),
                    dest.display()
                ),
            )
        })?;
        let mut mode = fs::metadata(dest)?.permissions();
        mode.set_mode(mode.mode() | 0o200);
        fs::set_permissions(dest, mode)?;
    }
    Ok(())
}

fn sign(target: &Path, entitlements: Option<&Path>) -> Result {
    let mut cmd = Command::new("/usr/bin/codesign");
    cmd.args(["--force", "--sign", "-"]);
    if let Some(path) = entitlements {
        cmd.arg("--entitlements").arg(path);
    }
    run(cmd.arg(target))?;
    Ok(())
}

fn build() -> Result {
    let apps = PathBuf::from(env::var("out")?).join("Applications");
    let files = PathBuf::from(env::var("files")?);
    let compiler = PathBuf::from(env::var("compiler")?);
    copy(&files, &apps)?;
    let app = apps.join("MCMonad.app");
    let contents = app.join("Contents");
    let core = apps.join("MCMonadCore.app");
    let resources = contents.join("Resources");
    let build = build_id::BuildId::parse(env::var("buildId")?.as_bytes())?;
    build.write(&contents)?;
    build.write(&core.join("Contents"))?;
    let brain = contents.join("MacOS/mcmonad");
    let stamp = run(Command::new(&brain).arg("--protocol-version"))?;
    let version = stamp
        .trim()
        .parse::<std::num::NonZeroU32>()
        .map_err(|e| format!("The bundled brain must report its positive protocol version. {e}"))?;
    fs::write(resources.join("protocol-version"), format!("{version}\n"))?;

    let mut code = entries(&contents.join("MacOS"))?;
    let entitlements = if compiler.as_os_str().is_empty() {
        fs::write(resources.join("minimal"), [])?;
        None
    } else {
        ghc::install(&compiler, &contents.join("GHC"), &mut code)?;
        for helper in entries(&core.join("Contents/Helpers"))? {
            let executable = if helper.is_dir() {
                helper.join("Contents/MacOS/mcmonad-links")
            } else {
                helper.clone()
            };
            macho::verify(&executable)?;
            sign(&helper, None)?;
        }
        Some(resources.join("mcmonad-core.entitlements"))
    };
    macho::verify(&core.join("Contents/MacOS/mcmonad-core"))?;
    macho::relocate(&contents, &mut code)?;
    if entitlements.is_some() {
        ghc::check(&compiler, &contents.join("GHC/topdir/package.conf.d"))?;
    }
    for image in code {
        sign(&image, None)?;
    }
    sign(&core, entitlements.as_deref())?;
    sign(&app, None)?;
    for bundle in [&app, &core] {
        run(Command::new("/usr/bin/codesign")
            .args(["--verify", "--deep", "--strict"])
            .arg(bundle))?;
    }
    println!("Signed both applications with protocol {version}.");
    Ok(())
}

fn main() -> ExitCode {
    match build() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!(
                "Could not assemble standalone McMonad apps. The build cannot be distributed. {e}"
            );
            ExitCode::FAILURE
        }
    }
}
