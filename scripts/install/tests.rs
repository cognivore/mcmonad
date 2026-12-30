use super::*;
use std::os::unix::fs::symlink;
use std::sync::atomic::{AtomicUsize, Ordering};

static NEXT: AtomicUsize = AtomicUsize::new(0);

fn isolated(body: impl FnOnce(&Path)) {
    let root = env::temp_dir().join(format!(
        "mcmonad installation {}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir(&root).unwrap();
    body(&root);
    fs::remove_dir_all(root).unwrap();
}

fn write_pair(dir: &Path, version: &str) {
    for name in APPS {
        fs::create_dir(dir.join(name)).unwrap();
        fs::write(dir.join(name).join("version"), version).unwrap();
    }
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
            pair::install(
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
        let first = pair::install(
            dir,
            |stage| {
                write_pair(stage, "first");
                Err(Failure::Invalid("Signing failed"))
            },
            || panic!("A signing failure must prevent compilation"),
        );
        assert!(matches!(first, Err(Failure::Invalid("Signing failed"))));
        previous(dir);
        let second = pair::install(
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
fn failed_second_swap_reverses_the_first_without_touching_a_link() {
    isolated(|dir| {
        fs::create_dir(dir.join(APP)).unwrap();
        fs::write(dir.join(APP).join("version"), "old").unwrap();
        symlink(dir.join(APP), dir.join(CORE)).unwrap();
        let change = pair::install(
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
fn preserve_recovery_material_on_a_paired_failure() {
    isolated(|dir| {
        write_pair(dir, "old");
        let change = pair::install(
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
fn reject_overlapping_activations() {
    isolated(|dir| {
        pair::install(
            dir,
            |stage| {
                assert!(matches!(
                    pair::install(dir, |_| unreachable!(), || unreachable!()),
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
    verify(&source).unwrap();
    verify(&minimal).unwrap();

    isolated(|home| {
        let apps = home.join("Applications");
        let config = home.join(".config/mcmonad");
        fs::create_dir_all(&config).unwrap();
        let binary = config.join(format!("mcmonad-{}-darwin", env::consts::ARCH));
        let marker = binary.with_extension("proto");
        let hs = config.join("mcmonad.hs");
        let sample = fs::canonicalize("example-configs/cognivore.hs").unwrap();
        symlink(sample, &hs).unwrap();
        let deploy = |from: &Path, policy| {
            pair::install(
                &apps,
                |stage| prepare(from, stage, OsStr::new("-")),
                || recompile(home, &apps, policy),
            )
        };
        deploy(&minimal, Policy::Fail).unwrap();
        assert!(!binary.exists());
        deploy(&source, Policy::Fail).unwrap();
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
            deploy(&source, Policy::Fail),
            Err(Failure::Tool(
                "build the configured desktop with the installed compiler",
                _
            ))
        ));
        assert_eq!(ids(), before);
        assert_eq!(fs::read(&marker).unwrap(), stamp);
        probe();
        verify(&apps).unwrap();
        assert!(fs::read_to_string(config.join("recompile.log"))
            .unwrap()
            .contains("invalidSyntheticBinding"));
        deploy(&source, Policy::Fallback).unwrap();
        assert!(!marker.exists());
        assert_eq!(ids()[2], before[2]);
        verify(&apps).unwrap();
    });
}
