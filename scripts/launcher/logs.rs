//! Rotate open append-only files once per local calendar day.
use super::{date, number, positive, private_file, regular, BRAIN_LOG, CORE_LOG, LAUNCHER_LOG};
use std::fs;
use std::io::{self, Read, Write};
use std::path::Path;

pub(super) fn rotate_one(dir: &Path, name: &str, keep: u32) -> io::Result<()> {
    let file = dir.join(name);
    if !file.try_exists()? {
        return Ok(());
    }
    let source = private_file().read(true).write(true).open(file)?;
    let source = regular(source, "The active McMonad log")?;
    // Enumerate only generations that exist. A large retention setting
    // cannot make startup probe billions of missing files.
    let mut generations = Vec::new();
    let prefix = format!("{name}.");
    for entry in fs::read_dir(dir)? {
        let base = entry?.file_name();
        let Some(suffix) = base.to_str().and_then(|s| s.strip_prefix(&prefix)) else {
            continue;
        };
        if let Some(n) = positive(suffix) {
            generations.push(n);
        }
    }
    generations.sort_unstable();
    for n in generations.into_iter().rev() {
        let old = dir.join(format!("{name}.{n}"));
        if n >= keep {
            fs::remove_file(old)?;
        } else {
            fs::rename(old, dir.join(format!("{name}.{}", n + 1)))?;
        }
    }

    // All three writers hold append descriptors across midnight. Preserve
    // their inode and truncate it only after a successful copy.
    let mut dest = private_file().write(true).create_new(true).open(dir.join(format!("{name}.1")))?;
    io::copy(&mut (&source).take(source.metadata()?.len()), &mut dest)?;
    source.set_len(0)
}

pub(super) fn rotate(dir: &Path, today: &str, keep: u32) -> io::Result<()> {
    let marker = dir.join(".mcmonad-logrotate-day");
    if marker.try_exists()? && number(&marker).is_ok_and(|day| day.to_string() == today) {
        return Ok(());
    }
    // Claim the day before shifting any history. A partial rotation must
    // not age the other logs again on every retry or launchd restart.
    let stamp = private_file().write(true).create(true).truncate(true).open(marker)?;
    writeln!(regular(stamp, "The rotation date")?, "{today}")?;
    for name in [CORE_LOG, BRAIN_LOG, LAUNCHER_LOG] {
        rotate_one(dir, name, keep)?;
    }
    log!("Rotated logs for {today} (retaining {keep} day(s))");
    Ok(())
}
