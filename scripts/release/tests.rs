use super::*;
use signing::reason;
use std::os::unix::fs::{symlink, DirBuilderExt};

fn arguments(args: &[&str]) -> Result<Job> {
    parse(args.iter().map(OsString::from))
}

#[test]
fn production_never_accepts_adhoc_or_development_selectors() {
    for bad in [
        "",
        "-",
        "Apple Development: Test",
        "Developer ID Application: ",
        "Developer ID Installer: Example",
        "123",
    ] {
        assert!(matches!(
            arguments(&["--first-signed-release", "--identity", bad, "."]),
            Err(Failure::Invalid(_))
        ));
    }
    let identity = "Developer ID Application: Example (1234567890)";
    assert!(arguments(&["--identity", identity, "--identity", identity, "."]).is_err());
    assert!(arguments(&["--proof", "--identity", "-", "."]).is_err());
    assert!(arguments(&["--identity", identity, "--previous"]).is_err());
    assert!(arguments(&["--identity", identity, "."]).is_err());
    assert!(arguments(&[
        "--identity",
        identity,
        "--first-signed-release",
        "--previous",
        "old",
        "."
    ])
    .is_err());
    assert!(arguments(&[
        "--identity",
        identity,
        "--first-signed-release",
        "--proof",
        "."
    ])
    .is_err());
    assert!(arguments(&["--identity", identity, "--previous", "old", "."]).is_ok());
    let dist = arguments(&["--first-signed-release", "--identity", identity, "."]).unwrap();
    let command = dist.signer.command(true);
    for flag in ["--timestamp", "runtime", "--preserve-metadata=entitlements"] {
        assert!(command.get_args().any(|arg| arg == flag));
    }
    let proof = arguments(&["--identity", identity, "--proof", "."]).unwrap();
    let command = proof.signer.command(false);
    assert!(command.get_args().any(|arg| arg == "--timestamp=none"));
    assert!(!command.get_args().any(|arg| arg == "--timestamp"));
}

#[test]
fn diagnostics_retain_recognized_causes_without_echoing_the_selector() {
    let selector = "AB".repeat(20);
    let text = format!("{selector}: no identity found");
    assert_eq!(reason(text.as_bytes()), "no identity found");
    assert!(!reason(format!("unknown identity: {selector}").as_bytes()).contains(&selector));
}

#[test]
fn apple_accepts_the_certificate_requirements() {
    let fingerprint = "ab".repeat(20);
    for args in [
        vec!["--first-signed-release", "--identity", &fingerprint, "."],
        vec!["--proof", "--identity", &fingerprint, "."],
        vec![
            "--proof",
            "--identity",
            "Apple Development: Test (1234567890)",
            ".",
        ],
        vec![
            "--first-signed-release",
            "--identity",
            "Developer ID Application: Test (1234567890)",
            ".",
        ],
    ] {
        let job = arguments(&args).unwrap();
        let status = Command::new("/usr/bin/csreq")
            .arg(format!("-r={}", job.signer.requirement))
            .arg("-t")
            .stdout(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(status.success());
    }
}

fn scratch(name: &str, body: impl FnOnce(&Path)) {
    let dir = env::temp_dir().join(format!("mcmonad sign {name} {}", std::process::id()));
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    body(&dir);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn native_tools_are_found_once_and_aliases_cannot_redirect_signing() {
    scratch("tools", |temp| {
        let root = temp.canonicalize().unwrap();
        let bin = root.join("GHC/bin");
        fs::create_dir_all(&bin).unwrap();
        let tool = bin.join("ghc-9");
        fs::copy(env::current_exe().unwrap(), &tool).unwrap();
        symlink("ghc-9", bin.join("ghc")).unwrap();
        fs::write(bin.join("script"), "#!/usr/bin/env node").unwrap();
        let mut code = Vec::new();
        collect(&root, &root, &mut code).unwrap();
        assert_eq!(code, vec![tool]);
        symlink("/usr/bin/true", bin.join("external")).unwrap();
        assert!(collect(&root, &root, &mut code).is_err());
    });
}

fn copy(from: &Path, to: &Path) {
    assert!(Command::new("/usr/bin/ditto")
        .arg(from)
        .arg(to)
        .status()
        .unwrap()
        .success());
    assert!(Command::new("/bin/chmod")
        .args(["-R", "u+w"])
        .arg(to)
        .status()
        .unwrap()
        .success());
}

// The command-line parser has no route to this identity.
fn local(stage: &Path, previous: Option<&Path>) -> Job {
    Job {
        signer: Signer {
            selector: "-".into(),
            requirement: "always".into(),
            mode: Mode::Proof,
        },
        stage: stage.to_owned(),
        previous: previous.map(Path::to_owned),
    }
}

#[test]
#[ignore = "needs MCMONAD_TEST_DESKTOP and MCMONAD_TEST_MINIMAL pointing at built app pairs"]
fn exercise_real_bundles_without_a_keychain_identity() {
    scratch("apps", |root| {
        let old = root.join("old/MCMonadCore.app");
        let desktop = root.join("desktop");
        let minimal = root.join("minimal");
        copy(
            Path::new(&env::var_os("MCMONAD_TEST_MINIMAL").unwrap()),
            &minimal,
        );
        copy(
            Path::new(&env::var_os("MCMONAD_TEST_DESKTOP").unwrap()),
            &desktop,
        );
        let extra = minimal.join("unrelated");
        fs::write(&extra, b"not part of the release").unwrap();
        assert!(
            matches!(release(local(&minimal, None)), Err(Failure::Invalid(reason)) if reason.contains("package root"))
        );
        fs::remove_file(extra).unwrap();
        let first = release(local(&minimal, None)).unwrap();
        copy(&minimal.join("MCMonadCore.app"), &old);
        assert_eq!(release(local(&minimal, Some(&old))).unwrap(), first);
        let newer = release(local(&desktop, None)).unwrap();
        assert_ne!(first, newer);
        let desktop_core = desktop.join("MCMonadCore.app");
        let partial = root.join("partial");
        fs::create_dir(&partial).unwrap();
        fs::rename(&desktop_core, partial.join("MCMonadCore.app")).unwrap();
        fs::rename(minimal.join("MCMonad.app"), partial.join("MCMonad.app")).unwrap();
        assert!(
            matches!(release(local(&partial, None)), Err(Failure::Io(step, _)) if step.contains("build identifiers"))
        );
        fs::rename(partial.join("MCMonadCore.app"), &desktop_core).unwrap();
        fs::rename(partial.join("MCMonad.app"), minimal.join("MCMonad.app")).unwrap();
        let ghc = desktop
            .join("MCMonad.app/Contents/GHC/bin/ghc")
            .canonicalize()
            .unwrap();
        let status = Command::new(CODESIGN)
            .arg("-dv")
            .arg(&ghc)
            .output()
            .unwrap();
        assert!(status.status.success());
        assert!(String::from_utf8_lossy(&status.stderr).contains("runtime"));
        let err = release(local(&minimal, Some(&desktop_core))).unwrap_err();
        assert!(
            matches!(err, Failure::Rejected(step, _, _) if step.contains("designated requirement"))
        );
        assert!(matches!(
            verify(&[ghc], DISTRIBUTION, "check distribution"),
            Err(Failure::Rejected(_, _, _))
        ));
    });
}
