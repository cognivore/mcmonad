//! Both signed bundles carry the same build identifier. It matches the
//! products to one another. The signature check establishes integrity.
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

const MARKER: &str = "Resources/mcmonad-build";
pub(super) const O_NONBLOCK: i32 = 0x04;
const O_NOFOLLOW: i32 = 0x0100;

/// Open the final path component itself, without waiting on a pipe.
pub(super) fn no_follow() -> OpenOptions {
    let mut options = File::options();
    options.custom_flags(O_NONBLOCK | O_NOFOLLOW);
    options
}

/// Inspect the descriptor that will actually supply or receive the data.
pub(super) fn regular(file: File, label: &str) -> io::Result<File> {
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, format!("{label} must be a regular file")));
    }
    Ok(file)
}

/// Missing markers are permitted on legacy installations. Read one byte
/// past the accepted size so a valid prefix cannot hide an oversized file.
pub(super) fn marker(path: &Path, label: &str, limit: usize) -> io::Result<Option<Vec<u8>>> {
    let file = match no_follow().read(true).open(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        result => regular(result?, label)?,
    };
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    Ok(Some(bytes))
}

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub struct BuildId([u8; 64]);

impl fmt::Display for BuildId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(std::str::from_utf8(&self.0).map_err(|_| fmt::Error)?)
    }
}

impl BuildId {
    pub fn parse(bytes: &[u8]) -> io::Result<Self> {
        match <[u8; 64]>::try_from(bytes) {
            Ok(id) if id.iter().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b)) => Ok(Self(id)),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Expected a 64-digit lowercase hexadecimal McMonad build ID. Reinstall both apps together.",
            )),
        }
    }

    pub fn write(self, contents: &Path) -> io::Result<()> {
        fs::create_dir_all(contents.join("Resources"))?;
        let file = no_follow().write(true).create(true).truncate(true).open(contents.join(MARKER))?;
        regular(file, "The McMonad build ID")?.write_all(&self.0)
    }

    fn read(contents: &Path) -> io::Result<Option<Self>> {
        marker(&contents.join(MARKER), "The McMonad build ID", 64)?.as_deref().map(Self::parse).transpose()
    }

    /// Unmarked pairs predate the build ID. A partial upgrade is never a pair.
    pub fn pair(launcher: &Path, core: &Path) -> io::Result<Option<Self>> {
        let left = Self::read(launcher)?;
        if left != Self::read(core)? {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "MCMonad.app and MCMonadCore.app are from different builds. Copy both apps from one archive.",
            ));
        }
        Ok(left)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn build_ids_are_bounded_canonical_and_paired() {
        let a = BuildId::parse(&[b'0'; 64]).unwrap();
        let b = BuildId::parse(&[b'f'; 64]).unwrap();
        for invalid in [&[b'a'; 63][..], &[b'a'; 65], &[b'A'; 64], &[b'g'; 64]] {
            assert_eq!(
                BuildId::parse(invalid).unwrap_err().kind(),
                io::ErrorKind::InvalidData
            );
        }
        let root = std::env::temp_dir().join(format!("mcmonad-marker-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let (left, right) = (root.join("app"), root.join("core"));
        let pair = || BuildId::pair(&left, &right);
        assert_eq!(pair().unwrap(), None);
        a.write(&left).unwrap();
        assert_eq!(pair().unwrap_err().kind(), io::ErrorKind::InvalidData);
        b.write(&right).unwrap();
        assert_eq!(pair().unwrap_err().kind(), io::ErrorKind::InvalidData);
        a.write(&right).unwrap();
        assert_eq!(pair().unwrap(), Some(a));
        fs::write(right.join(MARKER), [b'0'; 65]).unwrap();
        assert_eq!(pair().unwrap_err().kind(), io::ErrorKind::InvalidData);
        fs::remove_file(right.join(MARKER)).unwrap();
        symlink(left.join(MARKER), right.join(MARKER)).unwrap();
        assert!(pair().is_err());
        assert!(b.write(&right).is_err());
        assert_eq!(BuildId::read(&left).unwrap(), Some(a));
        fs::remove_dir_all(root).unwrap();
    }
}
