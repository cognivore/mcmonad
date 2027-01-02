use super::logs::rotate_one;
use super::*;
use std::fs;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::process::Stdio;

struct Fixture(PathBuf);

impl Fixture {
    fn new(name: &str) -> Self {
        let root = env::temp_dir().join(format!("mm <{name}> & {}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        Self(root.canonicalize().unwrap())
    }

    fn app(&self) -> App {
        App {
            contents: self.0.join("MCMonad.app/Contents"),
            open: self.0.join("open"),
            launchctl: self.0.join("launchctl"),
            home: self.0.clone(),
        }
    }

    fn programs(&self) -> App {
        let app = self.app();
        let fake = self.0.join("fixture");
        assert!(Command::new("rustc")
            .args(["--edition=2021", "-Dwarnings", "-o"])
            .arg(&fake)
            .arg(Path::new(file!()).with_file_name("fixture.rs"))
            .status()
            .unwrap()
            .success());
        for path in
            [&app.open, &app.launchctl, &app.launcher(), &self.0.join("MCMonadCore.app").join(CORE_EXE)]
        {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::copy(&fake, path).unwrap();
        }
        app
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

fn write(path: &Path, body: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, body).unwrap();
}

fn read(path: &Path) -> String {
    fs::read_to_string(path).unwrap_or_default()
}

#[test]
fn one_rotation_per_local_day_preserves_open_log_descriptors() {
    let fixture = Fixture::new("logs");
    let dir = &fixture.0;
    let log = dir.join(BRAIN_LOG);
    let mut live = append(&log).unwrap();
    let inode = live.metadata().unwrap().ino();
    for day in 1..=4 {
        write!(live, "before {day}").unwrap();
        let today = format!("202612{day:02}");
        rotate(dir, &today, 2).unwrap();
        assert_eq!(log.metadata().unwrap().ino(), inode);
        assert_eq!(read(&log), "");
        write!(live, "after {day}").unwrap();
        rotate(dir, &today, 2).unwrap();
        assert_eq!(read(&log), format!("after {day}"));
    }
    assert_eq!(read(&dir.join("mcmonad.log.1")), "after 3before 4");
    assert_eq!(read(&dir.join("mcmonad.log.2")), "after 2before 3");
    assert!(!dir.join("mcmonad.log.3").exists());
    rotate(dir, "20261205", 1).unwrap();
    assert!(!dir.join("mcmonad.log.2").exists());
}

#[test]
fn missing_oversized_and_invalid_protocol_stamps_reject_custom_binaries() {
    let fixture = Fixture::new("stamp");
    let path = fixture.0.join("stamp");
    assert!(number(&path).is_err());
    for text in [
        "",
        " ",
        "1 9",
        "019",
        " 19",
        "19 \n",
        "19\n\n",
        "NaN",
        "+19",
        "-1",
        "0",
        "4294967296",
        "19\0",
        "１",
        "19\r\n",
        &"9".repeat(65),
    ] {
        write(&path, text);
        assert!(number(&path).is_err(), "stamp accepted: {text:?}");
    }
    write(&path, "19\n");
    assert_eq!(number(&path).unwrap(), 19);
    write(&path, "4294967295");
    assert_eq!(number(&path).unwrap(), u32::MAX);
}

// A concurrent fork can briefly share a descriptor until its exec closes
// it. A lock still held after that handoff is a real leak. Keep all the
// exclusion checks below immediate and retry only the post-drop probes.
fn after_drop<T>(mut probe: impl FnMut() -> io::Result<T>) -> T {
    let started = Instant::now();
    loop {
        match probe() {
            Ok(value) => return value,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && started.elapsed() < Duration::from_secs(2) => {
                sleep(Duration::from_millis(10));
            }
            Err(e) => panic!("Could not reacquire the publication lock after its owner left. {e}"),
        }
    }
}

#[test]
fn first_compile_does_not_change_an_unlocked_launch() {
    let fixture = Fixture::new("first compile");
    let app = fixture.app();
    let config = app.configuration(false).unwrap();
    let dir = app.home.join(".config/mcmonad");
    assert!(!dir.exists());
    fs::create_dir_all(&dir).unwrap();
    let writer = append(&dir.join(".recompile.lock")).unwrap();
    writer.try_lock().unwrap();
    // Simulate the first compilation between the supervisor's config
    // check and its choice of program. Nothing should use this pair yet.
    let binary = dir.join(format!("mcmonad-{}-darwin", env::consts::ARCH));
    fs::copy(env::current_exe().unwrap(), &binary).unwrap();
    write(&binary.with_extension("proto"), "22");
    write(&app.contents.join("Resources/protocol-version"), "22");
    let default = path_var("MCMONAD_HASKELL_BIN").unwrap_or_else(|| app.contents.join("MacOS/mcmonad"));
    assert_eq!(app.brain(&config).get_program(), &default);
    drop(config);
    assert!(app.configuration(false).is_err());
    drop(writer);
    let next = after_drop(|| app.configuration(false));
    assert_eq!(app.brain(&next).get_program(), &binary);
    drop(next);
}

#[test]
fn launches_wait_for_a_complete_application_and_configuration() {
    let fixture = Fixture::new("publication");
    let app = fixture.programs();
    // An alias to the launcher must not let it read a pair in the middle
    // of an activation in the directory that holds the real sibling.
    let alias = Fixture::new("alias");
    std::os::unix::fs::symlink(fixture.0.join("MCMonad.app"), alias.0.join("MCMonad.app")).unwrap();
    let linked = alias.app();
    let dir = fixture.0.join(".config/mcmonad");
    fs::create_dir_all(&dir).unwrap();
    let update = File::open(&fixture.0).unwrap();
    update.try_lock().unwrap();
    for (name, candidate) in [("direct", &app), ("aliased", &linked)] {
        match candidate.installed() {
            Ok(_) => panic!("The {name} launcher read a pair while activation held its writer lock"),
            Err(e) => assert_eq!(e.kind(), io::ErrorKind::WouldBlock, "Unexpected {name} failure. {e}"),
        }
    }
    drop(update);
    let (guard, pair) = after_drop(|| linked.installed());
    assert_eq!(pair.bundle, fixture.0.join("MCMonadCore.app"));
    assert!(matches!(File::open(&fixture.0).unwrap().try_lock(), Err(TryLockError::WouldBlock)));
    drop(guard);
    let writer = append(&dir.join(".recompile.lock")).unwrap();
    writer.try_lock().unwrap();
    assert!(app.configuration(false).is_err());
    assert!(matches!(app.configuration(true).unwrap(), Configuration::Minimal));
    drop(writer);
    let stamp = after_drop(|| app.configuration(false));
    assert!(matches!(stamp, Configuration::Desktop(Some(_))));
    assert!(append(&dir.join(".recompile.lock")).unwrap().try_lock().is_err());
    drop(stamp);
    let next = append(&dir.join(".recompile.lock")).unwrap();
    after_drop(|| next.try_lock().map_err(Into::into));
}

#[test]
fn stamps_can_be_linked_but_log_rotation_needs_a_regular_file() {
    let fixture = Fixture::new("log-type");
    let dir = &fixture.0;
    let stamp = dir.join("stamp");
    let alias = dir.join("protocol");
    write(&stamp, "22\n");
    std::os::unix::fs::symlink(&stamp, &alias).unwrap();
    assert_eq!(number(&alias).unwrap(), 22);

    // Nonblocking open for read/write succeeds on a FIFO. Reject it before
    // shifting generations or truncating the last good log.
    let log = dir.join(BRAIN_LOG);
    let previous = dir.join(format!("{BRAIN_LOG}.1"));
    write(&previous, "the only copy");
    assert!(Command::new("/usr/bin/mkfifo").arg(&log).status().unwrap().success());
    assert_eq!(number(&log).unwrap_err().kind(), io::ErrorKind::InvalidData);
    let _reader = private_file().read(true).open(&log).unwrap();
    assert_eq!(append(&log).unwrap_err().kind(), io::ErrorKind::InvalidData);
    let receipt = build_id::marker(&log, "The receipt", 64);
    assert_eq!(receipt.unwrap_err().kind(), io::ErrorKind::InvalidData);
    let rotation = rotate_one(dir, BRAIN_LOG, 1);
    assert_eq!(read(&previous), "the only copy");
    assert_eq!(rotation.unwrap_err().kind(), io::ErrorKind::InvalidData);
}

#[test]
fn symlinks_cannot_redirect_launcher_writes() {
    let fixture = Fixture::new("logs-at-links");
    let target = fixture.0.join("other-file");
    write(&target, "unchanged");
    let link = fixture.0.join(BRAIN_LOG);
    std::os::unix::fs::symlink(&target, &link).unwrap();
    assert!(append(&link).is_err());
    assert!(rotate_one(&fixture.0, BRAIN_LOG, 1).is_err());
    assert_eq!(read(&target), "unchanged");
}

fn install_check(app: &App) {
    let file = app.home.join("Library/LaunchAgents/com.mcmonad.agent.plist");
    app.run(None).unwrap();
    let xml = read(&file);
    assert!(xml.contains("&lt;finder&gt; &amp;"));
    assert!(xml.contains("MCMonad.app/Contents/MacOS/mcmonad-launcher</string>"));
    assert!(xml.contains("<string>--daemon</string>"));
    assert!(Command::new("/usr/bin/plutil").arg("-lint").arg(&file).status().unwrap().success());
    app.run(None).unwrap(); // Already registered, no second launch.
    app.run(Some("--uninstall".as_ref())).unwrap();
    assert!(!file.exists());
    let domain = format!("gui/{}", darwin::uid());
    let actions = app.home.join("actions");
    assert_eq!(
        read(&actions),
        format!("bootstrap\t{domain}\t{}\nbootout\t--wait\t{domain}/{AGENT}\n", file.display())
    );
    write(&app.home.join("ctl-failure"), "");
    let error = app.run(Some("--install".as_ref())).unwrap_err();
    assert!(error.to_string().contains("bootstrap"));
    assert!(error.to_string().contains("78"));
    fs::remove_file(app.home.join("ctl-failure")).unwrap();

    // A failed bootstrap leaves the plist. Hold the daemon lock so a
    // regression into unsupervised startup cannot hang this test.
    assert!(file.is_file());
    let lock = append(&app.home.join("Library/Logs/.mcmonad-launcher.lock")).unwrap();
    lock.try_lock().unwrap();
    app.run(None).unwrap();
    assert!(app.home.join("agent-loaded").is_file(), "Finder must retry the failed bootstrap");
    app.run(Some("--uninstall".as_ref())).unwrap();

    // Only Home Manager may own the agent during a managed session.
    let previous = read(&actions);
    write(&app.home.join("hm"), "");
    app.run(None).unwrap();
    let error = app.run(Some("--install".as_ref())).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
    assert!(!file.exists());
    assert_eq!(read(&actions), previous);
    fs::remove_file(app.home.join("hm")).unwrap();
}

#[test]
fn finder_migrates_legacy_jobs_without_restarting_the_watched_pair() {
    let fixture = Fixture::new("finder");
    let app = fixture.programs();
    install_check(&app);
    let file = app.home.join("Library/LaunchAgents/com.mcmonad.agent.plist");
    let actions = app.home.join("actions");
    let left = app.contents.join("Resources/mcmonad-build");
    let right = app.home.join("MCMonadCore.app/Contents/Resources/mcmonad-build");
    write(&file, "legacy agent");
    write(&app.home.join("agent-loaded"), "");
    write(&actions, "");
    write(&left, &"a".repeat(64));
    assert_eq!(app.run(None).unwrap_err().kind(), io::ErrorKind::InvalidData);
    write(&right, &"b".repeat(64));
    assert_eq!(app.run(None).unwrap_err().kind(), io::ErrorKind::InvalidData);
    assert_eq!(read(&actions), "");
    assert_eq!(read(&file), "legacy agent");
    // Home Manager owns the running job even during a partial update.
    write(&app.home.join("hm"), "");
    app.run(None).unwrap();
    assert_eq!(read(&actions), "");
    fs::remove_file(app.home.join("hm")).unwrap();
    let mut mixed = Daemon(Daemon::command(&app).env("EXPECT_MIXED", "1").spawn().unwrap());
    mixed.wait(None);
    assert!(!app.home.join("Library/Logs").join(CORE_LOG).exists());
    assert!(!app.home.join("Library/Logs").join(BRAIN_LOG).exists());
    write(&right, &"a".repeat(64));
    write(&app.home.join("ctl-failure"), "");
    let error = app.run(None).unwrap_err();
    assert!(error.to_string().contains("bootout"));
    assert_eq!(read(&file), "legacy agent");
    assert!(!read(&actions).contains("bootstrap"));
    fs::remove_file(app.home.join("ctl-failure")).unwrap();
    write(&app.home.join("ctl-stalled"), "");
    let timeout = app.run(None).unwrap_err();
    assert_eq!(timeout.kind(), io::ErrorKind::TimedOut);
    assert_eq!(read(&file), "legacy agent");
    assert!(!read(&actions).contains("bootstrap"));
    fs::remove_file(app.home.join("ctl-stalled")).unwrap();
    write(&actions, "");
    app.run(None).unwrap();
    let watched = read(&file);
    let update = read(&actions);
    assert!(update.starts_with("bootout\t--wait\t"));
    assert!(update.contains("\nbootstrap\t"));
    assert_eq!(update.lines().count(), 2);
    app.run(None).unwrap();
    assert_eq!(read(&actions), update);
    // KeepAlive has relaunched the supervisor from the new pair. Opening
    // it again must not boot out the replacement. Exercise both the current
    // plist and a previous watcher with an obsolete image fingerprint.
    let comment = watched.lines().find(|line| line.trim_start().starts_with("<!--")).unwrap();
    for image in [app.launcher(), app.home.join("MCMonadCore.app").join(CORE_EXE)] {
        let replacement = app.home.join("new-image");
        fs::copy(&image, &replacement).unwrap();
        fs::rename(&replacement, image).unwrap();
        write(&actions, "");
        app.run(None).unwrap();
        app.run(None).unwrap();
        assert_eq!(read(&actions), "", "Finder restarted the supervised pair");
        let old = format!("    <!-- Installed McMonad images: {} 1:2 3:4 -->", "b".repeat(64));
        write(&file, &watched.replace(comment, &old));
    }
    for (receipt, compatible) in [
        ("unversioned 1:2 3:4", true),
        ("unversioned 1:2 3:4 5:6", false),
        ("unversioned 1:2", false),
        ("unversioned 1:2 3:four", false),
        ("unversioned 1:2 18446744073709551616:4", false),
        ("unknown 1:2 3:4", false),
        ("unversioned  1:2 3:4", false),
    ] {
        let marker = format!("    <!-- Installed McMonad images: {receipt} -->");
        let legacy = watched.replace(comment, &marker);
        write(&file, &legacy);
        write(&actions, "");
        app.run(None).unwrap();
        assert_eq!(read(&file), if compatible { &legacy } else { &watched }.as_str());
        assert_eq!(read(&actions), if compatible { "" } else { &update }, "receipt {receipt}");
    }
    write(&actions, "");
    app.run(Some("--install".as_ref())).unwrap();
    assert_eq!(read(&actions), update, "an explicit reinstall must refresh the agent");
    write(&actions, "");
    write(&file, &watched.replace(&format!("{comment}\n"), ""));
    app.run(None).unwrap();
    app.run(None).unwrap();
    assert_eq!(read(&actions), update, "a job predating automatic handoff must migrate once");
    app.run(Some("--uninstall".as_ref())).unwrap();
}

struct Daemon(Child);

impl Daemon {
    fn command(app: &App) -> Command {
        let mut cmd = Command::new(env::current_exe().unwrap());
        cmd.args(["--exact", "tests::processes", "--nocapture"])
            .env_clear()
            .env("HOME", &app.home)
            .env("TEST_MM_HOME", &app.home)
            .env("MCMONAD_LOG_RETAIN_DAYS", "1")
            .stdout(Stdio::null());
        cmd
    }

    fn wait(&mut self, trace: Option<&Path>) {
        until("supervisor exit", || self.0.try_wait().unwrap().is_some());
        let status = self.0.wait().unwrap();
        assert!(
            status.success(),
            "Expected a clean supervisor exit, observed {status}. {}",
            trace.map(read).unwrap_or_default()
        );
    }

    fn stop(mut self, signal: i32) {
        darwin::signal_child(&mut self.0, signal).unwrap();
        self.wait(None);
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if self.0.try_wait().unwrap().is_none() {
            darwin::signal_child(&mut self.0, darwin::TERM).unwrap();
            self.0.wait().unwrap();
        }
    }
}

fn until(what: &str, mut ready: impl FnMut() -> bool) {
    let start = Instant::now();
    while !ready() {
        assert!(start.elapsed() < Duration::from_secs(9), "Timed out waiting for {what}");
        sleep(Duration::from_millis(30));
    }
}

#[test]
fn failures_are_limited_independently_until_the_next_healthy_run() {
    let mut slot = Service::new("missing");
    let mut now = Instant::now();
    for seconds in [2, 4, 8, 16, 30, 30] {
        slot.ensure(now, || Err(io::ErrorKind::NotFound.into()));
        now += Duration::from_secs(seconds);
        assert_eq!(slot.next, now);
        slot.ensure(now - Duration::from_millis(1), || panic!("restart before deadline"));
    }
    assert!(slot.child.is_none());
}

#[test]
fn activation_waits_for_the_first_core_identity() {
    let fixture = Fixture::new("capture");
    let app = fixture.programs();
    let home = &app.home;
    let core = home.join("MCMonadCore.app").join(CORE_EXE);
    fs::copy(home.join("fixture"), app.contents.join("MacOS/mcmonad")).unwrap();
    write(&home.join("delay-start"), "");
    let trace = home.join("trace");
    let mut daemon = Daemon(Daemon::command(&app).stderr(append(&trace).unwrap()).spawn().unwrap());
    until("pending LaunchServices request", || home.join("opening").is_file());
    until("independent brain launch", || {
        read(&home.join("Library/Logs").join(BRAIN_LOG)).contains("mcmonad|")
    });
    let writer = File::open(home).unwrap();
    let result = writer.try_lock();
    fs::remove_file(home.join("delay-start")).unwrap();
    assert!(matches!(result, Err(TryLockError::WouldBlock)), "installer could unlink a starting core");
    until("core identity", || read(&trace).contains("Tracking the running core"));
    after_drop(|| writer.try_lock().map_err(Into::into));
    fs::copy(home.join("fixture"), home.join("new")).unwrap();
    fs::rename(home.join("new"), core).unwrap();
    drop(writer);
    daemon.wait(Some(&trace));
    assert_eq!(read(&home.join("core-stopped")), "15", "{}", read(&trace));
}

#[test]
fn startup_cannot_adopt_a_replacement_or_keep_an_exited_waiters_lock() {
    let fixture = Fixture::new("stale");
    let app = fixture.programs();
    let (guard, running) = app.installed().unwrap();
    let mut target = Core::Starting(guard);
    let mut waiter = Command::new(&app.launchctl).args(["print", "absent"]).spawn().unwrap();
    waiter.wait().unwrap();
    target.observe(Some(&mut waiter), &running).unwrap();
    assert!(matches!(target, Core::Idle));
    let writer = File::open(&app.home).unwrap();
    after_drop(|| writer.try_lock().map_err(Into::into));
    drop(writer);

    // Simulate a manual copy outside the writer lock. The new executable is
    // running at the original path, but has never belonged to this launch.
    let (guard, running) = after_drop(|| app.installed());
    let path = running.bundle.join(CORE_EXE);
    fs::copy(app.home.join("fixture"), app.home.join("new")).unwrap();
    fs::rename(app.home.join("new"), &path).unwrap();
    let mut sibling = Daemon(
        Command::new(&path)
            .env_clear()
            .env("HOME", &app.home)
            .env("TEST_MM_HOME", &app.home)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    until("replacement at the old path", || darwin::core_at(&path).unwrap().is_some());
    let until = Instant::now() + Duration::from_secs(5);
    let error = Core::Starting(guard).stop(Some(&mut sibling.0), &running, until).unwrap_err();
    assert!(error.to_string().contains("Refusing to signal the replacement"));
    let (guard, _) = app.installed().unwrap();
    let expired = Core::Starting(guard).stop(Some(&mut sibling.0), &running, Instant::now());
    assert_eq!(expired.unwrap_err().kind(), io::ErrorKind::TimedOut);
    let writer = File::open(&app.home).unwrap();
    after_drop(|| writer.try_lock().map_err(Into::into));
    assert!(sibling.0.try_wait().unwrap().is_none());
}

#[test]
fn processes() {
    // The test child uses only paths under the fixture, never the host's
    // launchctl, LaunchServices or application bundles.
    if let Some(dir) = path_var("TEST_MM_HOME") {
        let fixture = std::mem::ManuallyDrop::new(Fixture(dir));
        let result = fixture.app().run(Some("--daemon".as_ref()));
        if env::var_os("EXPECT_MIXED").is_some() {
            assert_eq!(result.unwrap_err().kind(), io::ErrorKind::InvalidData);
        } else {
            result.unwrap();
        }
        return;
    }
    let fixture = Fixture::new("processes");
    let app = fixture.programs();
    let home = &app.home;
    let fake = home.join("fixture");
    let core = home.join("MCMonadCore.app/Contents/MacOS/mcmonad-core");
    let copy = home.join("different/MCMonadCore.app/Contents/MacOS/mcmonad-core");
    let bundled = app.contents.join("MacOS/mcmonad");
    let override_bin = home.join("override");
    let compiler = app.contents.join("MacOS/mcmonad-ghc");
    let custom_name = format!("mcmonad-{}-darwin", env::consts::ARCH);
    let custom = home.join(".config/mcmonad").join(&custom_name);
    for path in [&copy, &bundled, &override_bin, &compiler, &custom] {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::copy(&fake, path).unwrap();
    }

    write(&app.contents.join("Resources/mcmonad-build"), &"a".repeat(64));
    write(&home.join("MCMonadCore.app/Contents/Resources/mcmonad-build"), &"a".repeat(64));
    let stamp = custom.with_extension("proto");
    write(&stamp, "18");
    write(&app.contents.join("Resources/protocol-version"), "19\n");
    let logs = home.join("Library/Logs");
    let brain_log = logs.join(BRAIN_LOG);
    let core_log = logs.join(CORE_LOG);

    let other_core = || {
        Daemon(
            Command::new(&copy)
                .arg(&core)
                .env_clear()
                .env("TEST_MM_HOME", home.join("different"))
                .env("HOME", home.join("different"))
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        )
    };
    let mut decoy = other_core();
    let trace = home.join("trace");
    let mut full = Daemon(
        Daemon::command(&app)
            .env("MCMONAD_HASKELL_BIN", &override_bin)
            .stderr(append(&trace).unwrap())
            .spawn()
            .unwrap(),
    );
    until("override and core", || {
        read(&brain_log).contains(&format!("override|{}|", compiler.display()))
            && read(&core_log).contains("mcmonad-core|")
    });
    let mut duplicate = Daemon(Daemon::command(&app).spawn().unwrap());
    duplicate.wait(None);

    until("first core generation", || read(&trace).contains("Tracking the running core"));
    write(&stamp, "19\n");
    write(&home.join("crash-override"), "");
    until("new matching custom binary", || read(&brain_log).contains(&format!("{custom_name}|")));
    assert_eq!(read(&core_log).lines().filter(|s| s.starts_with("mcmonad-core|")).count(), 1);
    write(&home.join("crash-mcmonad-core"), "");
    until("independent core respawn", || {
        read(&core_log).lines().filter(|s| s.starts_with("mcmonad-core|")).count() == 2
    });
    assert_eq!(read(&brain_log).matches(&format!("{custom_name}|")).count(), 1);
    until("replacement core generation", || read(&trace).matches("Tracking the running core").count() == 2);
    // A failed update swaps the old app back under the installation lock.
    let installing = File::open(home).unwrap();
    after_drop(|| installing.try_lock().map_err(Into::into));
    let previous = home.join("previous");
    fs::rename(app.launcher(), &previous).unwrap();
    fs::copy(&fake, app.launcher()).unwrap();
    until("paused supervision", || read(&trace).contains("Waiting for a complete installation"));
    fs::rename(&previous, app.launcher()).unwrap();
    drop(installing);
    until("same supervisor after rollback", || read(&trace).contains("Resuming supervision"));
    assert!(!home.join("core-stopped").exists());
    // A completed same-build replacement must trigger graceful retirement
    // even when launchd never sends TERM. Keep the unrelated core alive.
    fs::copy(&fake, home.join("replacement")).unwrap();
    fs::rename(home.join("replacement"), &core).unwrap();
    full.wait(Some(&trace));
    assert!(read(&trace).contains("Installed applications changed"));
    assert_eq!(read(&home.join("core-stopped")), "15");
    assert!(decoy.0.try_wait().unwrap().is_none());
    fs::remove_file(home.join("core-stopped")).unwrap();

    write(&app.contents.join("Resources/minimal"), "");
    fs::remove_file(&compiler).unwrap();
    let running = app.installed().unwrap().1;
    let alt = home.join("Overridden Core.app");
    fs::rename(home.join("MCMonadCore.app"), &alt).unwrap();
    // A developer can point the launcher at an independently built core.
    write(&alt.join("Contents/Resources/mcmonad-build"), &"b".repeat(64));
    let minimal = Daemon(
        Daemon::command(&app)
            .env("MCMONAD_CORE_APP", &alt)
            .env("MCMONAD_GHC", &copy)
            .env("MCMONAD_HASKELL_BIN", &custom)
            .spawn()
            .unwrap(),
    );
    until("minimal, with compiler and binary overrides stripped", || {
        read(&brain_log).contains("mcmonad||")
            && read(&core_log).lines().filter(|s| s.starts_with("mcmonad-core|")).count() == 3
    });
    assert!(read(&brain_log).contains("stderr from mcmonad"));
    minimal.stop(darwin::INT);
    assert_eq!(read(&home.join("core-stopped")), "15");
    assert!(decoy.0.try_wait().unwrap().is_none());

    fs::remove_file(home.join("core-stopped")).unwrap();
    write(&home.join("delay-start"), "");
    let late_trace = home.join("late-trace");
    let mut late = Daemon(
        Daemon::command(&app)
            .env("MCMONAD_CORE_APP", &alt)
            .stderr(append(&late_trace).unwrap())
            .spawn()
            .unwrap(),
    );
    until("pending LaunchServices request", || home.join("opening").is_file());
    darwin::signal_child(&mut late.0, darwin::TERM).unwrap();
    until("TERM before launch", || read(&late_trace).contains("Shutting down"));
    // Longer than the previous three 100ms lookup attempts, still well
    // inside the existing five-second shutdown deadline.
    sleep(Duration::from_millis(2200));
    fs::remove_file(home.join("delay-start")).unwrap();
    late.wait(Some(&late_trace));
    assert_eq!(read(&home.join("core-stopped")), "15", "{}", read(&late_trace));
    assert!(decoy.0.try_wait().unwrap().is_none());

    // If the waiter exits first, shut down only the generation observed
    // during startup. Newer processes can occupy the very same path.
    let task = darwin::core_at(&copy).unwrap().expect("synthetic core generation");
    let mut replacement = other_core();
    assert!(darwin::core_at(&copy).is_err(), "ambiguous core identity must be rejected");
    let mut waiter = Command::new(&app.launchctl).args(["print", "absent"]).spawn().unwrap();
    waiter.wait().unwrap();
    Core::Running(task).stop(Some(&mut waiter), &running, Instant::now()).unwrap();
    until("captured task stopped", || decoy.0.try_wait().unwrap().is_some());
    assert!(replacement.0.try_wait().unwrap().is_none());
}
