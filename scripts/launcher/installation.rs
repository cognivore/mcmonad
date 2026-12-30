//! A build stamp binds the two apps to one release. File identities also
//! distinguish a fresh copy of the same release from the running images.
use super::{build_id::BuildId, path_var, App, File, Path, PathBuf, CORE_EXE};
use std::io;
use std::os::unix::fs::MetadataExt;

#[derive(PartialEq)]
struct Image {
    device: u64,
    inode: u64,
}

fn image(path: &Path) -> io::Result<Image> {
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

impl std::fmt::Display for Release {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.build {
            Some(build) => write!(f, "{build}")?,
            None => f.write_str("unversioned")?,
        }
        write!(
            f,
            " {}:{} {}:{}",
            self.launcher.device, self.launcher.inode, self.core.device, self.core.inode
        )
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
