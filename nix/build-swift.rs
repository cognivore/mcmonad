#!/usr/bin/env rust-script
//! Compile the standalone products before adding the CLT test framework paths.
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, ExitStatus};

const CLT: &str = "/Library/Developer/CommandLineTools";
const FRAMEWORKS: &str = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks";
const LIBRARIES: &str = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib";

enum Failure {
    Setup(&'static str),
    File(&'static str, io::Error),
    Swift(&'static str, ExitStatus),
    MissingSuite(&'static str),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Setup(why) => f.write_str(why),
            Self::File(step, why) => write!(f, "Could not {step}. {why}"),
            Self::Swift(task, status) => write!(f, "Swift {task} returned {status}. Check the diagnostics above."),
            Self::MissingSuite(suite) => write!(f, "Swift reported no tests for {suite}. Check test discovery and the Command Line Tools installation."),
        }
    }
}

fn run() -> Result<(), Failure> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [source, profile] = args.as_slice() else {
        return Err(Failure::Setup(
            "Expected a Swift package and a build profile.",
        ));
    };
    let desktop = match profile.to_str() {
        Some("desktop") => true,
        Some("minimal") => false,
        _ => return Err(Failure::Setup("Select the desktop or minimal profile.")),
    };
    let source = Path::new(source);
    let output = PathBuf::from(
        env::var_os("out").ok_or(Failure::Setup("Nix must supply an output directory."))?,
    );
    let work = env::current_dir().map_err(|e| Failure::File("locate the build directory", e))?;
    let scratch = work.join(".build");
    let report = work.join("checks.xml");
    // Respect the builder's allocation. With zero or no setting SwiftPM
    // remains free to choose its own degree of parallelism.
    let jobs = env::var_os("NIX_BUILD_CORES").map(|value| {
        value.to_str().and_then(|s| s.parse::<u32>().ok())
            .ok_or(Failure::Setup("NIX_BUILD_CORES must be an unsigned integer for SwiftPM."))
    }).transpose()?.unwrap_or(0);
    let swift = |task: &'static str, options: &[&str]| {
        let mut cmd = Command::new("/usr/bin/swift");
        cmd.current_dir(source)
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("HOME", &work)
            .env("DEVELOPER_DIR", CLT)
            .env("SDKROOT", format!("{CLT}/SDKs/MacOSX.sdk"))
            .args([task, "-c", "release", "--disable-sandbox", "--scratch-path"])
            .arg(&scratch)
            .arg("--cache-path")
            .arg(work.join("cache"))
            .arg("--config-path")
            .arg(work.join("config"))
            .arg("--security-path")
            .arg(work.join("security"))
            .args(options);
        if jobs > 0 {
            cmd.arg("--jobs").arg(jobs.to_string());
        }
        if task == "test" {
            // AppKit launch and the local socket fixtures share one main actor.
            // Keep each real reply deadline independent of unrelated UI tests.
            cmd.arg("--no-parallel").arg("--xunit-output").arg(&report);
        }
        let status = cmd
            .status()
            .map_err(|e| Failure::File("start the Swift toolchain", e))?;
        if !status.success() {
            return Err(Failure::Swift(task, status));
        }
        Ok(())
    };
    swift("build", &[])?;
    let install = |src: PathBuf, dst: &str| {
        fs::copy(src, output.join(dst))
            .map_err(|e| Failure::File("install a Swift build product", e))
    };
    fs::create_dir_all(output.join("bin"))
        .map_err(|e| Failure::File("create the binary directory", e))?;
    let bin = scratch.join("release");
    if desktop {
        install(bin.join("mcmonad-core"), "bin/mcmonad-core")?;
        install(bin.join("mcmonad-links"), "bin/mcmonad-links")?;
        let icons = source.join("Sources/MCMonadCore/Resources");
        fs::create_dir(output.join("Resources"))
            .map_err(|e| Failure::File("create the resource directory", e))?;
        for icon in ["MenuBarIcon.png", "MenuBarIcon@2x.png"] {
            install(icons.join(icon), &format!("Resources/{icon}"))?;
        }
    } else {
        install(bin.join("mcmonad-minimal"), "bin/mcmonad-core")?;
    }
    let search = format!("-F{FRAMEWORKS}");
    swift(
        "test",
        &[
            "--disable-xctest",
            "--enable-swift-testing",
            "--enable-testable-imports",
            "-Xswiftc",
            &search,
            "-Xlinker",
            &search,
            "-Xlinker",
            "-rpath",
            "-Xlinker",
            FRAMEWORKS,
            "-Xlinker",
            "-rpath",
            "-Xlinker",
            LIBRARIES,
        ],
    )?;
    // Some CLT versions exit successfully when no Swift Testing runner loaded.
    let xml =
        fs::read_to_string(report).map_err(|e| Failure::File("read Swift's test report", e))?;
    for suite in [
        "ServerChecks",
        "AskChecks",
        "AwakeChecks",
        "CaptureChecks",
        "IndexChecks",
        "LaterChecks",
        "LauncherChecks",
        "LinksChecks",
        "MenuChecks",
        "QueryChecks",
        "SearchChecks",
        "ProcessChecks",
        "TimerChecks",
        "VoiceChecks",
    ] {
        if (desktop || suite == "ServerChecks") && !xml.contains(&format!("classname=\"{suite}.")) {
            return Err(Failure::MissingSuite(suite));
        }
    }
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Swift build incomplete. {e}");
            ExitCode::FAILURE
        }
    }
}
