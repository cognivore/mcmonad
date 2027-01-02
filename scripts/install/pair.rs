//! Stage replacements beside their destinations. Each directory changes
//! atomically. A failure in the second replacement or final check reverses
//! the completed replacements in the opposite order.
use super::{build_id::no_follow, identify, Failure, Result, Step, APPS};
use std::ffi::CString;
use std::fs::{self, DirBuilder, File, TryLockError};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::Path;

// Hold each directory through rollback so its inode cannot be reused.
fn pin(path: &Path) -> Result<File> {
    no_follow()
        .read(true)
        .open(path)
        .step("pin the application directory")
}

pub(super) fn destination(path: &Path) -> Result<Option<File>> {
    match path.symlink_metadata() {
        Ok(m) if m.is_dir() => {
            let previous = pin(path)?;
            identify(path)?;
            Ok(Some(previous))
        }
        Ok(_) => Err(Failure::Invalid(
            "Expected a real application directory. Move the conflicting file or symlink aside.",
        )),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(Failure::Io("inspect the installed application", e)),
    }
}

// Cooperating writers hold the Applications lock. Detect replacements between
// steps, including a moved backup, but stat and rename are separate syscalls.
fn require_same_directory(path: &Path, pinned: &File) -> io::Result<()> {
    let expected = pinned.metadata()?;
    let actual = path.symlink_metadata()?;
    if !actual.is_dir() || (actual.dev(), actual.ino()) != (expected.dev(), expected.ino()) {
        return Err(io::Error::other(
            "An application directory changed during installation. Leaving the replacement in place.",
        ));
    }
    Ok(())
}

unsafe extern "C" {
    fn renamex_np(from: *const i8, to: *const i8, flags: u32) -> i32;
}

// In both directions the new app moves from source to destination. An
// existing app moves the other way, or the destination must still be absent.
fn rename(from: &Path, to: &Path, new: &File, previous: Option<&File>) -> io::Result<()> {
    const RENAME_SWAP: u32 = 2;
    const RENAME_EXCL: u32 = 4;
    require_same_directory(from, new)?;
    let flags = match previous {
        Some(old) => {
            require_same_directory(to, old)?;
            RENAME_SWAP
        }
        None => RENAME_EXCL,
    };
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both path buffers are NUL-terminated and live across the syscall.
    if unsafe { renamex_np(from.as_ptr(), to.as_ptr(), flags) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

// Check again after staging. Only a completed move has an undo action.
fn publish(stage: &Path, target: &Path, name: &str) -> Result<impl FnOnce() -> io::Result<()>> {
    let staged = stage.join(name);
    let installed = target.join(name);
    let new = pin(&staged)?;
    let previous = destination(&installed)?;
    rename(&staged, &installed, &new, previous.as_ref())
        .step("put the signed application in place")?;
    Ok(move || rename(&installed, &staged, &new, previous.as_ref()))
}

#[derive(Debug, Eq, PartialEq)]
pub enum Outcome {
    Reused,
    Replaced,
}

// Wait at most six seconds while a supervisor identifies its starting
// core. A concurrent writer still rejects a second activation immediately.
pub(super) fn lock_for_activation(lock: &File, mut pause: impl FnMut()) -> io::Result<()> {
    for _ in 0..60 {
        match lock.try_lock() {
            Err(TryLockError::WouldBlock) => {
                lock.try_lock_shared()?;
                lock.unlock()?;
                pause();
            }
            result => return result.map_err(Into::into),
        }
    }
    lock.try_lock().map_err(Into::into)
}

pub fn install(
    target: &Path,
    reusable: impl FnOnce() -> Result<bool>,
    prepare: impl FnOnce(&Path) -> Result,
    finish: impl FnOnce() -> Result,
) -> Result<Outcome> {
    fs::create_dir_all(target).step("create the Applications directory")?;
    let lock = File::open(target).step("open the Applications directory")?;
    lock_for_activation(&lock, || std::thread::sleep(std::time::Duration::from_millis(100)))
        .step("lock Applications for a single activation. Retry when McMonad finishes starting or updating")?;
    // A live process can lose its Accessibility grant if its mapped image
    // is unlinked, even when the replacement is byte-for-byte identical.
    if reusable()? {
        finish()?;
        return Ok(Outcome::Reused);
    }
    let stage = target.join(format!(".mcmonad-stage-{}", std::process::id()));
    DirBuilder::new()
        .mode(0o700)
        .create(&stage)
        .step("reserve a private staging directory")?;
    let mut applied = Vec::with_capacity(APPS.len());
    let outcome = prepare(&stage).and_then(|()| {
        for name in APPS {
            applied.push(publish(&stage, target, name)?);
        }
        finish()
    });
    if let Err(primary) = outcome {
        let failures: Vec<_> = applied
            .into_iter()
            .rev()
            .filter_map(|undo| undo().err())
            .collect();
        if !failures.is_empty() {
            // One or more old bundles are still here. Never clean those up.
            return Err(Failure::Rollback(Box::new(primary), stage, failures));
        }
        return match fs::remove_dir_all(stage) {
            Ok(()) => Err(primary),
            Err(e) => Err(Failure::Cleanup(Box::new(primary), e)),
        };
    }
    if let Err(e) = fs::remove_dir_all(&stage) {
        eprintln!(
            "Both applications were installed. Could not remove the previous copies from {}. {e}",
            stage.display()
        );
    }
    Ok(Outcome::Replaced)
}
