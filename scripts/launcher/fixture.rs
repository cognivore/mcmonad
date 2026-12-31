//! Compiled only by the supervisor tests. All paths are under the fixture home.
use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{self, Command};
use std::time::Duration;

fn append(file: &Path) -> fs::File {
    OpenOptions::new().create(true).append(true).open(file).unwrap()
}

fn main() {
    let exe = env::current_exe().unwrap();
    let name = exe.file_name().unwrap().to_str().unwrap();
    let args: Vec<String> = env::args().skip(1).collect();
    if name == "launchctl" {
        let home = exe.parent().unwrap();
        let loaded = home.join("agent-loaded");
        match args[0].as_str() {
            "print" if args[1].ends_with("/com.mcmonad.agent") && loaded.is_file() => (),
            "print" if args[1].ends_with("/org.nix-community.home.mcmonad") && home.join("hm").is_file() => {
                ()
            }
            "print" => process::exit(113),
            "bootstrap" | "bootout" => {
                if args[0] == "bootout" {
                    assert_eq!(args[1], "--wait");
                }
                writeln!(append(&home.join("actions")), "{}", args.join("\t")).unwrap();
                if home.join("ctl-failure").exists() {
                    process::exit(78);
                }
                if home.join("ctl-stalled").exists() {
                    std::thread::sleep(Duration::from_secs(20));
                }
                if args[0] == "bootstrap" {
                    fs::write(loaded, "").unwrap();
                } else {
                    fs::remove_file(loaded).unwrap();
                }
            }
            _ => panic!("unexpected launchctl operation"),
        }
        return;
    }

    let home = PathBuf::from(env::var_os("TEST_MM_HOME").unwrap());
    assert_eq!(Some(home.as_os_str()), env::var_os("HOME").as_deref());
    if name == "open" {
        assert_eq!(&args[..2], &["-W", "--stdout"]);
        assert_eq!(&args[3], "--stderr");
        assert_eq!(args[2], args[4]);
        assert_eq!(args[5], "--env");
        let (owner, launched) = args[6].strip_prefix("MCMONAD_SUPERVISOR=").unwrap().split_once(':').unwrap();
        assert!(owner.parse::<i32>().unwrap() > 1);
        assert!(launched.parse::<u64>().unwrap() > 0);
        let app = Path::new(&args[7]);
        let log = home.join("Library/Logs/mcmonad-core.log");
        assert_eq!(Path::new(&args[2]), log);
        assert!(app.starts_with(&home));
        if home.join("delay-start").exists() {
            // Simulate a LaunchServices launch that was still pending on TERM.
            fs::write(home.join("opening"), "").unwrap();
            for _ in 0..200 {
                if !home.join("delay-start").exists() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        let status = Command::new(app.join("Contents/MacOS/mcmonad-core"))
            .stdout(append(&log))
            .stderr(append(&log))
            .status()
            .unwrap();
        if let Some(signal) = status.signal() {
            fs::write(home.join("core-stopped"), signal.to_string()).unwrap();
        }
        return;
    }
    let ghc = env::var("MCMONAD_GHC").unwrap_or_default();
    let override_bin = env::var("MCMONAD_HASKELL_BIN").unwrap_or_default();
    println!("{name}|{ghc}|{override_bin}");
    eprintln!("stderr from {name}");
    for _ in 0..1200 {
        if !home.exists() {
            return;
        }
        if fs::remove_file(home.join(format!("crash-{name}"))).is_ok() {
            process::exit(23);
        }
        std::thread::sleep(Duration::from_millis(25));
    }
}
