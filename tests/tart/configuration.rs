//! Exercise the same entry points as a Home Manager rebuild and an
//! explicit Option-Q binding. The synthetic config runs only in the guest.
use crate::guest::{wait, Failure, Guest, Run};
use crate::{BRAIN, CORE};
use std::num::NonZeroU32;

const SOURCE: &str = r#"import MCMonad
import qualified Data.Map.Strict as Map

main :: IO ()
main = mcmonad defaultConfig
    { startupHook = io (writeFile "/tmp/mcmonad-active" "first")
    , mcKeys = \c -> Map.insert (optionMask, kQ) restart (defaultKeys c)
    , ocrIndex = False
    }
"#;

pub fn exercise(guest: &Guest) -> Run<()> {
    let pid = |path| -> Run<NonZeroU32> {
        guest
            .exec("Identifying the guest process", &["pgrep", "-x", "-f", path])?
            .parse()
            .map_err(|_| Failure::Setup("Expected one guest process."))
    };
    let check = |label: &str| {
        wait("the configured startup hook", 45, || {
            let generation =
                guest.exec("Reading the startup hook result", &["cat", "/tmp/mcmonad-active"])?;
            Ok((generation != label).then(|| "the previous revision was still active".into()))
        })
    };
    let healthy = || {
        guest
            .exec(
                "Querying the custom desktop",
                &["/Applications/MCMonad.app/Contents/MacOS/mcmonadctl", "status"],
            )
            .map(drop)
    };
    let custom = "/Users/admin/[.]config/mcmonad/mcmonad-aarch64-darwin( --resume)?";
    let server = pid(CORE)?;
    guest.configuration(SOURCE)?;
    guest.compile()?;
    guest.exec("Reloading the guest brain", &["pkill", "-TERM", "-x", "-f", BRAIN])?;
    check("first")?;
    let selected = pid(custom)?;
    healthy()?;
    eprintln!("PASS the bundled compiler builds a configuration and the launcher selects it");

    guest.configuration("main = invalidSyntheticBinding\n")?;
    let reload = || guest.ui("key code 12 using option down").map(drop);
    reload()?;
    wait("a failed compilation report", 30, || {
        let report = "/Users/admin/.config/mcmonad/recompile.log";
        guest.exec("Waiting for the private error report", &["test", "-f", report])?;
        guest
            .exec("Checking the private error report", &["grep", "-q", "invalidSyntheticBinding", report])?;
        Ok(None)
    })?;
    healthy()?;
    if pid(custom)? != selected || pid(CORE)? != server {
        return Err(Failure::Setup("A rejected build restarted a working process."));
    }
    eprintln!("PASS an invalid edit leaves the configured brain and daemon running");

    guest.configuration(&SOURCE.replace("\"first\"", "\"second\""))?;
    reload()?;
    check("second")?;
    healthy()?;
    if pid(custom)? != selected || pid(CORE)? != server {
        return Err(Failure::Setup("A successful restart replaced a process instead of executing in place."));
    }
    eprintln!("PASS Option-Q installs the corrected configuration without restarting the daemon");
    Ok(())
}
