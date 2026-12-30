//! Relocate the configured package environment and compiler together.
use super::{copy, entries, name, run, Result};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;

const ROOT: &str = "${pkgroot}";
const LIBS: &str = "${pkgroot}/../../Frameworks";

fn settings(input: &str) -> Result<String> {
    input
        .split('"')
        .map(|s| {
            if !s.starts_with("/nix/store/") {
                return Ok(s.to_string());
            }
            let (_, bin) = s
                .rsplit_once("/bin/")
                .ok_or_else(|| format!("Cannot relocate an unknown GHC tool setting {s}"))?;
            if bin.is_empty() || bin.contains('/') {
                return Err(format!("Expected a tool basename, got {bin}").into());
            }
            Ok(format!("/usr/bin/{bin}"))
        })
        .collect::<Result<Vec<_>>>()
        .map(|fields| fields.join("\""))
}

// Nix's package database points to each package's own prefix. Only path
// fields are rewritten. Do not leave broken documentation or C header
// links into the build machine in the new database.
fn relocate(input: &str, version: &str, platforms: &str) -> Result<String> {
    let mut output = String::new();
    let mut field = "";
    let prefix = format!("lib/ghc-{version}/lib/");
    for line in input.lines() {
        if !line.starts_with(char::is_whitespace) {
            if let Some((key, _)) = line.split_once(':') {
                field = key;
            }
        }
        if matches!(field, "haddock-interfaces" | "haddock-html") {
            continue;
        }
        let mut tail = line;
        while let Some((before, store)) = tail.split_once("/nix/store/") {
            output.push_str(before);
            let end = store
                .find(|c: char| c.is_whitespace() || c == '"')
                .unwrap_or(store.len());
            let (item, rest) = store.split_at(end);
            tail = rest;
            let (_, path) = item
                .split_once('/')
                .ok_or("GHC package path lacks a library directory")?;
            if let Some(lib) = path.strip_prefix(&prefix) {
                output.push_str(&format!("{ROOT}/{lib}"));
            } else if path == "lib/links" {
                output.push_str(platforms);
            } else if path == "lib" {
                output.push_str(LIBS);
            } else if field == "include-dirs" && path.starts_with("include") {
                // Clang supplies the system headers through the selected SDK.
            } else if field == "data-dir" && path.starts_with("share/") {
                output.push_str(ROOT);
            } else {
                return Err(format!("Unrecognized GHC package path {path} in field {field}. Check the pinned compiler layout.").into());
            }
        }
        output.push_str(tail);
        output.push('\n');
    }
    Ok(output)
}

fn pkg(compiler: &Path, db: &Path, action: &str) -> Result {
    run(Command::new(compiler.join("bin/ghc-pkg"))
        .arg("--global-package-db")
        .arg(db)
        .args(["--no-user-package-db", action]))?;
    Ok(())
}

pub fn install(compiler: &Path, ghc: &Path, code: &mut Vec<PathBuf>) -> Result {
    let query = |option: &str| run(Command::new(compiler.join("bin/ghc")).arg(option));
    let version = query("--numeric-version")?;
    let prefix = PathBuf::from(query("--print-libdir")?.trim());
    let support = prefix
        .parent()
        .ok_or("GHC needs a support directory")?
        .join("bin");
    let bin = ghc.join("bin");
    fs::create_dir_all(&bin)?;
    for tool in entries(&support)? {
        let dest = bin.join(name(&tool)?);
        let original = tool.canonicalize()?;
        if name(&tool)? == name(&original)? {
            copy(&tool, &dest)?;
            code.push(dest);
        } else {
            symlink(name(&original)?, dest)?;
        }
    }

    let top = ghc.join("topdir");
    fs::create_dir_all(&top)?;
    symlink("topdir", ghc.join("lib"))?;
    let mut targets = Vec::new();
    for child in entries(&prefix)? {
        let item = name(&child)?;
        let dest = top.join(item);
        match item {
            "package.conf.d" => continue,
            "settings" => fs::write(dest, settings(&fs::read_to_string(child)?)?)?,
            _ => {
                copy(&child, &dest)?;
                if !dest.is_dir() {
                    continue;
                }
                let dylibs: Vec<_> = entries(&dest)?
                    .into_iter()
                    .filter(|f| f.extension().is_some_and(|ext| ext == "dylib"))
                    .collect();
                if !dylibs.is_empty() {
                    targets.push(item.to_string());
                    code.extend(dylibs);
                }
            }
        }
    }
    if targets.is_empty() {
        return Err("Cannot find GHC's platform libraries".into());
    }
    fs::write(ghc.join("platform"), targets.join("\n"))?;
    let platforms = targets
        .iter()
        .map(|p| format!("{ROOT}/{p}"))
        .collect::<Vec<_>>()
        .join(" ");
    let db = top.join("package.conf.d");
    fs::create_dir(&db)?;
    for file in entries(&prefix.join("package.conf.d"))? {
        if file.extension().is_some_and(|ext| ext == "conf") {
            let content = relocate(&fs::read_to_string(&file)?, version.trim(), &platforms)?;
            fs::write(db.join(name(&file)?), content)?;
        }
    }
    pkg(compiler, &db, "recache")
}

pub fn check(compiler: &Path, db: &Path) -> Result {
    pkg(compiler, db, "check")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn external_c_libraries_and_ghc_paths_are_distinct() -> Result {
        let example = "library-dirs: /nix/store/pkg/lib/ghc-9/lib/mcmonad /nix/store/iconv/lib\ndynamic-library-dirs: /nix/store/ghc/lib/links\nhaddock-html: /nix/store/doc/share/doc\n";
        let output = relocate(example, "9", "boot extra")?;
        assert_eq!(
            output,
            format!("library-dirs: {ROOT}/mcmonad {LIBS}\ndynamic-library-dirs: boot extra\n")
        );
        assert!(relocate("library-dirs: /nix/store/pkg/unexpected", "9", "boot").is_err());
        assert_eq!(
            settings("(\"cc\",\"/nix/store/clang/bin/cc\")")?,
            "(\"cc\",\"/usr/bin/cc\")"
        );
        Ok(())
    }
}
