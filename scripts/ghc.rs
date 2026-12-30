#!/usr/bin/env rust-script
//! Run the bundled compiler from its current install location.
use std::env;
use std::fs;
use std::io;
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitCode};

fn launch() -> io::Result<()> {
    let exe = env::current_exe()?;
    let contents = exe.ancestors().nth(2).ok_or_else(|| {
        io::Error::other("The compiler launcher must be installed in MCMonad.app/Contents/MacOS")
    })?;
    let ghc = contents.join("GHC");
    let top = ghc.join("topdir");
    let target = fs::read_to_string(ghc.join("platform"))?;
    let frameworks = contents.join("Frameworks");
    let mut cmd = Command::new(ghc.join("bin/ghc"));
    cmd.env_remove("DEVELOPER_DIR")
        .env_remove("SDKROOT")
        .arg(format!("-B{}", top.display()))
        .arg(format!("-L{}", frameworks.display()));
    for lib in std::iter::once(frameworks).chain(target.lines().map(|platform| top.join(platform)))
    {
        cmd.args(["-optl-Xlinker", "-optl-rpath", "-optl-Xlinker"])
            .arg(format!("-optl{}", lib.display()));
    }
    Err(cmd.args(env::args_os().skip(1)).exec())
}

fn main() -> ExitCode {
    match launch() {
        Err(e) => {
            eprintln!(
                "Could not start the bundled compiler. Check the installation of MCMonad.app. {e}"
            );
            ExitCode::FAILURE
        }
        Ok(()) => ExitCode::SUCCESS,
    }
}
