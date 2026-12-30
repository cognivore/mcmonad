//! Traverse each dynamic library once. Rewrite dependencies in one
//! install_name_tool invocation per image before sealing any signatures.
use super::{copy, name, run, Result};
use std::collections::BTreeMap;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, PartialEq)]
enum Load<'a> {
    Id,
    Dependency(&'a str),
    Search(&'a str),
}

fn loads(text: &str) -> impl Iterator<Item = Load<'_>> {
    let mut cmd = "";
    text.lines().filter_map(move |raw| {
        let line = raw.trim();
        if let Some(kind) = line.strip_prefix("cmd ") {
            cmd = kind;
        }
        let (field, _) = line.rsplit_once(" (offset ")?;
        if cmd == "LC_RPATH" {
            return field.strip_prefix("path ").map(Load::Search);
        }
        let path = field.strip_prefix("name ")?;
        match cmd {
            "LC_ID_DYLIB" => Some(Load::Id),
            "LC_LOAD_DYLIB"
            | "LC_LOAD_WEAK_DYLIB"
            | "LC_LAZY_LOAD_DYLIB"
            | "LC_LOAD_UPWARD_DYLIB"
            | "LC_REEXPORT_DYLIB" => Some(Load::Dependency(path)),
            _ => None,
        }
    })
}

fn inspect(file: &Path) -> Result<String> {
    run(Command::new("otool").arg("-l").arg(file))
}

pub fn verify(file: &Path) -> Result {
    for load in loads(&inspect(file)?) {
        if let Load::Dependency(p) | Load::Search(p) = load {
            if p.starts_with("/nix/store/") {
                return Err(format!(
                    "{} still loads {p}. A standalone app has no Nix store.",
                    file.display()
                )
                .into());
            }
        }
    }
    Ok(())
}

fn unversioned(file: &str) -> Option<String> {
    let stem = file.strip_suffix(".dylib")?;
    let mut plain = stem;
    while let Some((base, part)) = plain.rsplit_once('.') {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            break;
        }
        plain = base;
    }
    (plain != stem).then(|| format!("{plain}.dylib"))
}

pub fn relocate(contents: &Path, images: &mut Vec<PathBuf>) -> Result {
    let dir = contents.join("Frameworks");
    std::fs::create_dir(&dir)?;
    let mut installed = BTreeMap::new();
    let mut at = 0;
    while at < images.len() {
        let file = images[at].clone();
        at += 1;
        let framework = file.parent() == Some(&dir);
        let parent = file
            .parent()
            .ok_or("An executable must be inside the app")?;
        let depth = parent.strip_prefix(contents)?.components().count();
        let relative = format!("@loader_path/{}Frameworks/", "../".repeat(depth));
        let listing = inspect(&file)?;
        let mut edit = Command::new("install_name_tool");
        let mut local = false;
        let mut rpath = false;
        for load in loads(&listing) {
            match load {
                Load::Id if framework => {
                    edit.arg("-id").arg(format!("@rpath/{}", name(&file)?));
                }
                Load::Dependency(dep) if dep.starts_with("/nix/store/") => {
                    let source = Path::new(dep);
                    let base = name(source)?;
                    let real = source.canonicalize()?;
                    if let Some(other) = installed.get(base) {
                        if other != &real {
                            return Err(format!("Two different libraries require the same install name {base}. Cannot choose a safe ABI.").into());
                        }
                    } else {
                        let target = dir.join(base);
                        copy(source, &target)?;
                        images.push(target);
                        installed.insert(base.to_string(), real);
                    }
                    // Re-exports must use the same install name as the target.
                    let target = if framework {
                        local = true;
                        format!("@rpath/{base}")
                    } else {
                        format!("{relative}{base}")
                    };
                    edit.args(["-change", dep, &target]);
                }
                Load::Search(path) if path.starts_with("/nix/store/") => {
                    edit.args(["-delete_rpath", path]);
                }
                Load::Search("@loader_path") => rpath = true,
                _ => {}
            }
        }
        if local && !rpath {
            edit.args(["-add_rpath", "@loader_path"]);
        }
        if edit.get_args().len() != 0 {
            run(edit.arg(&file))?;
            verify(&file)?;
        }
    }
    for base in installed.keys() {
        if let Some(short) = unversioned(base) {
            // A recompiled configuration can ask ld for -lfoo.
            symlink(base, dir.join(short))?;
        }
    }
    println!("Relocated {} runtime libraries.", installed.len());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn distinguish_names_dependencies_and_search_paths() {
        let listing = "/nix/store/header:\n  cmd LC_ID_DYLIB\n  name /nix/store/lib.dylib (offset 24)\n  cmd LC_REEXPORT_DYLIB\n  name /nix/store/lib with space.dylib (offset 24)\n cmd LC_RPATH\n path @loader_path (offset 12)";
        assert_eq!(
            loads(listing).collect::<Vec<_>>(),
            [
                Load::Id,
                Load::Dependency("/nix/store/lib with space.dylib"),
                Load::Search("@loader_path")
            ]
        );
        assert_eq!(
            unversioned("lib.name.2.0.dylib").as_deref(),
            Some("lib.name.dylib")
        );
        assert_eq!(unversioned("lib.name.dylib"), None);
    }
}
