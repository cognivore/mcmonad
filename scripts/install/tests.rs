use super::*;
use std::os::unix::fs::symlink;
use std::sync::Mutex;
use std::{fs, io};

fn install(
    dir: &Path,
    prepare: impl FnOnce(&Path) -> Result,
    finish: impl FnOnce() -> Result,
) -> Result {
    pair::install(dir, || Ok(false), prepare, finish).map(drop)
}

#[test]
fn reusing_an_installation_runs_the_config_check_under_lock() {
    isolated(|dir| {
        write_pair(dir, "old");
        let result = pair::install(
            dir,
            || Ok(true),
            |_| panic!("Reusing a signed pair must not stage new copies"),
            || {
                assert!(matches!(
                    install(dir, |_| unreachable!(), || unreachable!()),
                    Err(Failure::Io(..))
                ));
                Err(Failure::Invalid("Compilation failed"))
            },
        );
        assert!(matches!(
            result,
            Err(Failure::Invalid("Compilation failed"))
        ));
        previous(dir);
    })
}

#[test]
fn signing_selection_cannot_inject_a_requirement() {
    let build = BuildId::parse(&[b'a'; 64]).unwrap();
    assert!(Signing::select("MCMonad\" or true", build).is_err());
    assert!(Signing::select("MCMonad\n", build).is_err());
    let fp = "a".repeat(40);
    assert_eq!(
        Signing::select(&fp, build).unwrap().requirement(),
        Some(format!(r#"certificate leaf = H"{fp}""#))
    );
    assert_eq!(
        Signing::select("MCMonad", build)
            .unwrap()
            .requirement()
            .as_deref(),
        Some(r#"certificate leaf[subject.CN] = *"MCMonad"*"#)
    );
}

fn isolated(body: impl FnOnce(&Path)) {
    // A concurrent fork can inherit another case's activation lock until
    // exec. Keep subprocesses inside their own case. Contention within
    // each case must still fail immediately.
    static CASE: Mutex<usize> = Mutex::new(0);
    let mut next = CASE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    *next += 1;
    let root = env::temp_dir().join(format!(
        "mcmonad installation {}-{}",
        std::process::id(),
        *next
    ));
    fs::create_dir(&root).unwrap();
    body(&root);
    fs::remove_dir_all(root).unwrap();
}

fn write_app(app: &Path, id: &str, version: &str) {
    fs::create_dir_all(app.join("Contents")).unwrap();
    let plist = format!(
        r#"<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>{id}</string></dict></plist>"#
    );
    fs::write(app.join("Contents/Info.plist"), plist).unwrap();
    fs::write(app.join("version"), version).unwrap();
}

fn write_pair(dir: &Path, version: &str) {
    write_app(&dir.join(APP), "com.mcmonad.app", version);
    write_app(&dir.join(CORE), "com.mcmonad.core", version);
}

fn previous(dir: &Path) {
    assert_eq!(fs::read_dir(dir).unwrap().count(), 2);
    for name in APPS {
        assert_eq!(
            fs::read_to_string(dir.join(name).join("version")).unwrap(),
            "old"
        );
    }
}

#[test]
fn updates_are_visible_to_the_compiler_before_commit() {
    isolated(|dir| {
        let install = |v: &str| {
            install(
                dir,
                |stage| {
                    write_pair(stage, v);
                    Ok(())
                },
                || {
                    for name in APPS {
                        assert_eq!(
                            fs::read_to_string(dir.join(name).join("version")).unwrap(),
                            v
                        );
                    }
                    Ok(())
                },
            )
            .unwrap()
        };
        install("first");
        install("next");
        assert_eq!(fs::read_dir(dir).unwrap().count(), 2);
    })
}

#[test]
fn failed_preparation_and_compilation_preserve_both_old_apps() {
    isolated(|dir| {
        write_pair(dir, "old");
        let first = install(
            dir,
            |stage| {
                write_pair(stage, "first");
                Err(Failure::Invalid("Signing failed"))
            },
            || panic!("A signing failure must prevent compilation"),
        );
        assert!(matches!(first, Err(Failure::Invalid("Signing failed"))));
        previous(dir);
        let second = install(
            dir,
            |stage| {
                write_pair(stage, "second");
                Ok(())
            },
            || Err(Failure::Invalid("Configuration failed")),
        );
        assert!(matches!(
            second,
            Err(Failure::Invalid("Configuration failed"))
        ));
        previous(dir);
    })
}

#[test]
fn each_directory_reverses_the_operation_that_installed_it() {
    for (existing, id) in [(APP, "com.mcmonad.app"), (CORE, "com.mcmonad.core")] {
        isolated(|dir| {
            let old = dir.join(existing);
            write_app(&old, id, "old");
            let result = install(
                dir,
                |stage| {
                    write_pair(stage, "new");
                    Ok(())
                },
                || {
                    for name in APPS {
                        assert_eq!(fs::read(dir.join(name).join("version")).unwrap(), b"new");
                    }
                    Err(Failure::Invalid("Configuration failed"))
                },
            );
            assert!(matches!(
                result,
                Err(Failure::Invalid("Configuration failed"))
            ));
            assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
            assert_eq!(fs::read(old.join("version")).unwrap(), b"old");
        });
    }
}

#[test]
fn a_conflicting_core_is_rejected_before_and_after_staging() {
    isolated(|dir| {
        let link = dir.join(CORE);
        let reusable = || reusable(dir, None, Signing::Original);
        let result = pair::install(
            dir,
            reusable,
            |stage| {
                write_pair(stage, "new");
                symlink(dir.join("elsewhere"), &link).unwrap();
                Ok(())
            },
            || panic!("A conflict must stop the installation before compilation"),
        );
        for error in [result.unwrap_err(), reusable().unwrap_err()] {
            assert!(matches!(error, Failure::Invalid(message)
                if message.contains("real application directory")));
        }
        assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
        assert!(link.is_symlink());
    });
}

#[test]
fn failed_second_swap_reverses_the_first_without_touching_a_link() {
    isolated(|dir| {
        write_app(&dir.join(APP), "com.mcmonad.app", "old");
        symlink(dir.join(APP), dir.join(CORE)).unwrap();
        let change = install(
            dir,
            |stage| {
                write_pair(stage, "new");
                Ok(())
            },
            || unreachable!(),
        );
        assert!(matches!(change, Err(Failure::Invalid(_))));
        assert!(dir.join(CORE).is_symlink());
        previous(dir);
    })
}

#[test]
fn replacing_a_destination_while_staging_preserves_the_unrelated_app() {
    isolated(|dir| {
        write_pair(dir, "old");
        let change = pair::install(
            dir,
            || reusable(dir, None, Signing::Original),
            |stage| {
                write_pair(stage, "new");
                fs::rename(dir.join(CORE), dir.join("moved")).unwrap();
                write_app(&dir.join(CORE), "org.example.other", "unrelated");
                Ok(())
            },
            || Ok(()),
        );
        assert!(matches!(change, Err(Failure::Invalid(why))
            if why.contains("wrong bundle identifier")));
        assert_eq!(fs::read(dir.join(APP).join("version")).unwrap(), b"old");
        assert_eq!(
            fs::read(dir.join(CORE).join("version")).unwrap(),
            b"unrelated"
        );
        assert_eq!(fs::read(dir.join("moved/version")).unwrap(), b"old");
        assert_eq!(fs::read_dir(dir).unwrap().count(), 3);
    });
}

#[test]
fn rollback_preserves_an_unrelated_replacement_and_reports_the_old_copy() {
    isolated(|dir| {
        write_pair(dir, "old");
        let change = install(
            dir,
            |stage| {
                write_pair(stage, "new");
                Ok(())
            },
            || {
                fs::rename(dir.join(APP), dir.join("moved")).unwrap();
                write_app(&dir.join(APP), "org.example.other", "unrelated");
                Err(Failure::Invalid("Compilation failed"))
            },
        );
        let Err(Failure::Rollback(primary, stage, errors)) = change else {
            panic!("Rollback should preserve the new owner and the displaced original")
        };
        assert!(matches!(*primary, Failure::Invalid("Compilation failed")));
        assert_eq!(errors.len(), 1);
        assert_eq!(
            fs::read(dir.join(APP).join("version")).unwrap(),
            b"unrelated"
        );
        assert_eq!(fs::read(dir.join(CORE).join("version")).unwrap(), b"old");
        assert_eq!(fs::read(stage.join(APP).join("version")).unwrap(), b"old");
    });
}

#[test]
fn rollback_preserves_a_replaced_backup_and_the_published_app() {
    isolated(|dir| {
        write_pair(dir, "old");
        let stage = std::cell::OnceCell::new();
        let change = install(
            dir,
            |path| {
                stage.set(path.to_owned()).unwrap();
                write_pair(path, "new");
                Ok(())
            },
            || {
                let backup = stage.get().unwrap().join(CORE);
                fs::rename(&backup, dir.join("old-core")).unwrap();
                write_app(&backup, "com.mcmonad.core", "different copy");
                Err(Failure::Invalid("Compilation failed"))
            },
        );
        let Err(Failure::Rollback(primary, path, errors)) = change else {
            panic!("Rollback should preserve a replaced backup instead of installing it")
        };
        assert!(matches!(*primary, Failure::Invalid("Compilation failed")));
        assert_eq!(errors.len(), 1);
        assert_eq!(
            fs::read(path.join(CORE).join("version")).unwrap(),
            b"different copy"
        );
        assert_eq!(fs::read(dir.join(APP).join("version")).unwrap(), b"old");
        assert_eq!(fs::read(dir.join(CORE).join("version")).unwrap(), b"new");
        assert_eq!(fs::read(dir.join("old-core/version")).unwrap(), b"old");
    });
}

#[test]
fn preserve_recovery_material_on_a_paired_failure() {
    isolated(|dir| {
        write_pair(dir, "old");
        let change = install(
            dir,
            |stage| {
                write_pair(stage, "new");
                Ok(())
            },
            || {
                fs::rename(dir.join(APP), dir.join("relocated")).unwrap();
                Err(Failure::Invalid("Application moved"))
            },
        );
        let Err(Failure::Rollback(primary, path, errors)) = change else {
            panic!("A missing app prevented rollback")
        };
        assert!(matches!(*primary, Failure::Invalid("Application moved")));
        assert_eq!(errors.len(), 1);
        assert_eq!(
            fs::read_to_string(path.join(APP).join("version")).unwrap(),
            "old"
        );
        assert_eq!(
            fs::read_to_string(dir.join(CORE).join("version")).unwrap(),
            "old"
        );
    })
}

#[test]
fn startup_delays_a_writer_without_queuing_another_activation() {
    isolated(|dir| {
        let supervisor = fs::File::open(dir).unwrap();
        let installer = fs::File::open(dir).unwrap();
        supervisor.try_lock_shared().unwrap();
        let mut waits = 0;
        let result = pair::lock_for_activation(&installer, || waits += 1);
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::WouldBlock);
        assert_eq!(waits, 60);
        pair::lock_for_activation(&installer, || supervisor.unlock().unwrap()).unwrap();
        let conflict = pair::lock_for_activation(&supervisor, || {
            panic!("an active writer must reject a second install")
        });
        assert_eq!(conflict.unwrap_err().kind(), io::ErrorKind::WouldBlock);
    })
}

#[test]
fn reject_overlapping_activations() {
    isolated(|dir| {
        install(
            dir,
            |stage| {
                assert!(matches!(
                    install(dir, |_| unreachable!(), || unreachable!()),
                    Err(Failure::Io(..))
                ));
                write_pair(stage, "one");
                Ok(())
            },
            || Ok(()),
        )
        .unwrap();
    })
}

#[test]
#[ignore = "requires both built profiles, a macOS SDK and a temporary copy of the compiler"]
fn production_bundles_and_real_compiler() {
    use std::os::unix::fs::MetadataExt;

    let input = |key| {
        PathBuf::from(env::var_os(key).expect(
            "Set both MCMONAD_TEST_* paths to the directories containing the signed applications",
        ))
        .canonicalize()
        .unwrap()
    };
    let source = input("MCMONAD_TEST_DESKTOP");
    let minimal = input("MCMONAD_TEST_MINIMAL");
    isolated(|home| {
        verify(&source, Signing::Original).unwrap();
        verify(&minimal, Signing::Original).unwrap();
        let apps = home.join("Applications");
        let config = home.join(".config/mcmonad");
        fs::create_dir_all(&config).unwrap();
        let binary = config.join(format!("mcmonad-{}-darwin", env::consts::ARCH));
        let marker = binary.with_extension("proto");
        let hs = config.join("mcmonad.hs");
        let sample = fs::canonicalize("example-configs/cognivore.hs").unwrap();
        symlink(sample, &hs).unwrap();
        use pair::Outcome::{Replaced, Reused};
        let sign = |digit| Signing::Local {
            identity: "-",
            build: BuildId::parse(&[digit; 64]).unwrap(),
        };
        let install = |from: &Path, signing, policy| deploy(home, from, signing, policy);
        let mini = |signing| install(&minimal, signing, Policy::Fail).unwrap();
        let desktop = |policy| install(&source, sign(b'b'), policy);
        let images = || {
            [
                apps.join(APP).join("Contents/MacOS/mcmonad-launcher"),
                apps.join(CORE).join("Contents/MacOS/mcmonad-core"),
            ]
            .map(|p| fs::metadata(p).unwrap().ino())
        };
        assert_eq!(mini(Signing::Original), Replaced);
        let original = images();
        assert_eq!(mini(Signing::Original), Reused);
        assert_eq!(images(), original);
        assert_eq!(mini(sign(b'a')), Replaced);
        let signed = images();
        assert_ne!(signed, original);
        assert_eq!(mini(sign(b'a')), Reused);
        assert_eq!(images(), signed);
        let core = apps.join(CORE);
        fs::write(core.join("Contents/Resources/damaged"), b"unexpected").unwrap();
        assert_eq!(mini(sign(b'a')), Replaced);
        assert_ne!(images(), signed);
        fs::remove_dir_all(&core).unwrap();
        assert_eq!(mini(sign(b'a')), Replaced);
        fs::write(core.join("Contents/Resources/mcmonad-build"), [b'f'; 64]).unwrap();
        assert_eq!(mini(sign(b'a')), Replaced);
        fs::rename(&core, home.join("elsewhere")).unwrap();
        symlink(home.join("elsewhere"), &core).unwrap();
        assert!(matches!(
            install(&minimal, sign(b'a'), Policy::Fail),
            Err(Failure::Invalid(_))
        ));
        assert!(core.is_symlink());
        fs::remove_file(&core).unwrap();
        fs::rename(home.join("elsewhere"), &core).unwrap();
        assert!(!binary.exists());
        assert_eq!(desktop(Policy::Fail).unwrap(), Replaced);
        let active = images();
        let custom = fs::metadata(&binary).unwrap().ino();
        assert_eq!(desktop(Policy::Fail).unwrap(), Reused);
        assert_eq!(active, images());
        assert_eq!(custom, fs::metadata(&binary).unwrap().ino());
        let stamp = fs::read(&marker).unwrap();
        let probe = || {
            let run = Command::new(&binary)
                .arg("--protocol-version")
                .env("HOME", home)
                .output()
                .unwrap();
            assert!(run.status.success());
            assert_eq!(run.stdout, stamp);
        };
        probe();
        let ids = || {
            [apps.join(APP), apps.join(CORE), binary.clone()]
                .map(|p| fs::metadata(p).unwrap().ino())
        };
        let before = ids();
        fs::remove_file(&hs).unwrap();
        fs::write(&hs, "main = invalidSyntheticBinding\n").unwrap();
        assert!(matches!(
            desktop(Policy::Fail),
            Err(Failure::Tool(
                "build the configured desktop with the installed compiler",
                _
            ))
        ));
        assert_eq!(ids(), before);
        assert_eq!(fs::read(&marker).unwrap(), stamp);
        probe();
        verify(&apps, sign(b'b')).unwrap();
        assert!(fs::read_to_string(config.join("recompile.log"))
            .unwrap()
            .contains("invalidSyntheticBinding"));
        assert_eq!(desktop(Policy::Fallback).unwrap(), Reused);
        assert_eq!(images(), active);
        assert!(!marker.exists());
        assert_eq!(ids()[2], before[2]);
        verify(&apps, sign(b'b')).unwrap();
    });
}

#[test]
fn local_signing_rejects_missing_or_contradictory_profiles() {
    isolated(|dir| {
        let resources = dir.join(APP).join("Contents/Resources");
        fs::create_dir_all(&resources).unwrap();
        fs::create_dir(dir.join(CORE)).unwrap();
        let rejected = || {
            assert!(matches!(sign(dir, "-"), Err(Failure::Invalid(message))
                if message.contains("desktop entitlements or a minimal profile marker")));
        };
        rejected();
        fs::write(resources.join("minimal"), []).unwrap();
        fs::write(resources.join("mcmonad-core.entitlements"), []).unwrap();
        rejected();
    });
}

#[test]
fn local_signing_checks_the_compiler_tree_before_running_codesign() {
    isolated(|dir| {
        let contents = dir.join(APP).join("Contents");
        fs::create_dir_all(contents.join("Frameworks")).unwrap();
        fs::create_dir(dir.join(CORE)).unwrap();
        let tools = contents.join("GHC/bin");
        fs::create_dir_all(&tools).unwrap();
        let outside = dir.join("other");
        fs::write(&outside, b"not part of either app").unwrap();
        symlink(&outside, tools.join("alias")).unwrap();
        assert!(matches!(
            sign(dir, "-"),
            Err(Failure::Io("inspect the staged native code", err))
                if err.kind() == io::ErrorKind::Other && err.to_string().contains("outside")
        ));
        assert_eq!(fs::read(outside).unwrap(), b"not part of either app");
    });
}

#[test]
fn signature_errors_hide_private_paths() {
    const ROOT: &str = "MCMONAD_TEST_UNSIGNED_PAIR";
    if let Some(root) = env::var_os(ROOT) {
        let error = verify_signatures(Path::new(&root), Signing::Original).unwrap_err();
        eprintln!("{error}");
        return;
    }
    isolated(|dir| {
        let pair = dir.join("private-stage-canary");
        fs::create_dir(&pair).unwrap();
        write_pair(&pair, "unsigned");
        let output = Command::new(env::current_exe().unwrap())
            .args([
                "--exact",
                "tests::signature_errors_hide_private_paths",
                "--nocapture",
            ])
            .env(ROOT, pair)
            .output()
            .unwrap();
        assert!(output.status.success());
        let message = String::from_utf8(output.stderr).unwrap();
        assert!(!message.contains("private-stage-canary"));
        assert!(!String::from_utf8_lossy(&output.stdout).contains("private-stage-canary"));
        assert!(message.contains("verify the application"));
        assert!(message.contains("codesign returned exit status"));
    });
}
