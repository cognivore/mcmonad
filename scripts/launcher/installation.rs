//! A build stamp binds the two apps to one release. File identities also
//! distinguish a fresh copy of the same release from the running images.
use super::{build_id::BuildId, darwin, path_var, App, File, Path, PathBuf, CORE_EXE};
use std::io;
use std::os::unix::fs::MetadataExt;

#[derive(PartialEq)]
pub(super) struct Image {
    device: u64,
    inode: u64,
}

pub(super) fn image(path: &Path) -> io::Result<Image> {
    let m = path.metadata()?;
    if !m.is_file() || m.mode() & 0o111 == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Both McMonad apps need executable programs"));
    }
    Ok(Image { device: m.dev(), inode: m.ino() })
}

#[derive(PartialEq)]
pub(super) struct Release {
    build: Option<BuildId>,
    launcher: Image,
    core: Image,
    pub(super) bundle: PathBuf,
}

impl Release {
    pub(super) fn running_core(&self) -> io::Result<Option<darwin::Core>> {
        let path = self.bundle.join(CORE_EXE);
        let task = darwin::core_at(&path)?;
        // A manual replacement may ignore the publication lock. Never adopt
        // a new task just because its executable now occupies the old path.
        if image(&path)? != self.core {
            return Err(io::Error::other(
                "The sibling executable changed during startup. Refusing to signal the replacement",
            ));
        }
        Ok(task)
    }
}

impl App {
    pub(super) fn launcher(&self) -> PathBuf {
        self.contents.join("MacOS/mcmonad-launcher")
    }

    // Keep this guard through both launches. A failed installer can reverse a
    // swap before releasing its exclusive lock, leaving this generation live.
    pub(super) fn installed(&self) -> io::Result<(File, Release)> {
        let lock = self.installation()?;
        let (bundle, build) = match path_var("MCMONAD_CORE_APP") {
            Some(dev) => (dev.canonicalize()?, None),
            None => {
                let sibling = self.contents.join("../../MCMonadCore.app").canonicalize()?;
                let build = BuildId::pair(&self.contents, &sibling.join("Contents"))?;
                (sibling, build)
            }
        };
        let launcher = image(&self.launcher())?;
        let core = image(&bundle.join(CORE_EXE))?;
        Ok((lock, Release { build, launcher, core, bundle }))
    }
}
