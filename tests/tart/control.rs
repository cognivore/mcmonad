//! Exercise the installed client against the guest's own query socket.
//! The two named documents share one PID, so focus and PID alone cannot
//! identify the window we move.

use crate::frames::{expect, App::*, Slot::*};
use crate::guest::{run, wait, Failure, Guest, Run};
use crate::Action::FocusNext;
use std::num::NonZeroU32;

const CLIENT: &str = "/Applications/MCMonad.app/Contents/MacOS/mcmonadctl";

#[derive(Debug, PartialEq)]
struct Notes {
    focused: NonZeroU32,
    other: NonZeroU32,
}

fn notes(reply: &str, pid: NonZeroU32) -> Run<Notes> {
    // Project only IDs from the single v1 receipt. Do not assume a workspace
    // index or a particular order of the windows in the stack.
    let fields = run(
        "Reading the workspace control receipt",
        "4",
        &[
            "jq",
            "-s",
            "--argjson",
            "pid",
            &pid.to_string(),
            r#"select(length == 1) | .[0] | select(.version == 1 and .ok == true)
               | .state | select(.current == "1" and .focused.pid == $pid)
               | .focused.windowId, (.workspaces[] | select(.tag == "1")
                 | .windows[] | select(.pid == $pid) | .windowId)"#,
        ],
        Some(reply.as_bytes()),
    )?;
    if fields.lines().count() > 3 {
        return Err(Failure::Setup("TextEdit still has a third managed window."));
    }
    let mut ids = fields.lines().map(str::parse::<NonZeroU32>);
    if let (Some(Ok(focused)), Some(Ok(a)), Some(Ok(b)), None) =
        (ids.next(), ids.next(), ids.next(), ids.next())
    {
        if a != b && (focused == a || focused == b) {
            return Ok(Notes { focused, other: if focused == a { b } else { a } });
        }
    }
    Err(Failure::Setup("Expected two distinct TextEdit windows on workspace 1 with one of them focused."))
}

fn stale(reply: &str) -> Run<()> {
    let check = r#"length == 1 and (.[0] | .version == 1 and .ok == false and .error == "StaleWindow")"#;
    run("Verifying StaleWindow", "4", &["jq", "-es", check], Some(reply.as_bytes())).map(drop)
}

pub fn exercise(guest: &Guest, pid: NonZeroU32) -> Run<()> {
    let status = || notes(&guest.exec("Reading enabled workspace control status", &[CLIENT, "status"])?, pid);
    // TextEdit can hide Settings instead of destroying its window. Allow
    // five two-second visibility checks for its retirement. Require exactly
    // two documents and the corresponding focus before sending any command.
    let mut selected = None;
    wait("both TextEdit IDs and document focus in workspace status", 14, || match status() {
        Ok(pair) => {
            selected = Some(pair);
            Ok(None)
        }
        Err(Failure::Setup(reason)) => Ok(Some(reason.into())),
        Err(e) => Err(e),
    })?;
    let initial = selected.ok_or(Failure::Setup("No TextEdit document was selected."))?;
    let window = initial.focused.to_string();
    let owner = pid.to_string();
    let shift = |from, to| [CLIENT, "shift", &window, &owner, from, to];
    let front_document = |prefix: &'static str| {
        wait("the expected TextEdit document to take focus", 10, || {
            let title = guest.ui(r#"name of window 1 of process "TextEdit""#)?;
            Ok((!title.starts_with(prefix)).then(|| "the other document remained active".into()))
        })
    };

    // Focus the original before moving the second. A mistaken fallback
    // to the focused document would park the wrong one.
    guest.press(FocusNext)?;
    front_document("mcmonad-note")?;
    let reversed = Notes { focused: initial.other, other: initial.focused };
    if status()? != reversed {
        return Err(Failure::Setup("The brain and TextEdit disagree on the focused document."));
    }

    stale(&guest.rejected("Submitting a stale source workspace", &shift("2", "3"))?)?;
    if status()? != reversed {
        return Err(Failure::Setup("A stale shift changed the selected windows or their focus."));
    }
    let home = [(Terminal, Middle), (SecondNote, Left), (OriginalNote, Right), (Finder, Parked)];
    expect(
        guest,
        "workspace control rejects a stale source without moving either note",
        Some(TextEdit),
        &home,
    )?;

    // Never retry a mutation. Only poll the independent AX observations.
    guest.exec("Moving the second document to workspace 3", &shift("1", "3"))?;
    expect(
        guest,
        "workspace control parks only the selected TextEdit document",
        Some(TextEdit),
        &[(Terminal, Left), (OriginalNote, Wide), (SecondNote, Parked), (Finder, Parked)],
    )?;
    guest.exec("Viewing the moved document", &[CLIENT, "view", "3"])?;
    expect(
        guest,
        "workspace 3 reveals only the selected document",
        Some(TextEdit),
        &[(SecondNote, Full), (OriginalNote, Parked), (Terminal, Parked), (Finder, Parked)],
    )?;
    guest.exec("Returning the second document to workspace 1", &shift("3", "1"))?;
    expect(
        guest,
        "shifting the document back leaves workspace 3 empty",
        None,
        &[(SecondNote, Parked), (OriginalNote, Parked), (Terminal, Parked), (Finder, Parked)],
    )?;
    guest.exec("Returning to the original workspace", &[CLIENT, "view", "1"])?;
    expect(guest, "workspace control restores both documents and Terminal", Some(TextEdit), &home)?;
    front_document("mcmonad-second")?;
    if status()? != initial {
        return Err(Failure::Setup(
            "Restoration did not recover the same two window IDs and the second note's focus.",
        ));
    }
    Ok(())
}

#[test]
fn select_exactly_two_real_ids_and_only_the_expected_rejection() {
    let pid = NonZeroU32::new(7).unwrap();
    let status = r#"{"version":1,"ok":true,"state":{"current":"1","focused":{"windowId":51,"pid":7},
        "workspaces":[{"tag":"3","screen":null,"windows":[]},{"tag":"1","screen":0,"windows":[
          {"windowId":41,"pid":7},{"windowId":42,"pid":9},{"windowId":51,"pid":7}]}]}}"#;
    let pair = notes(status, pid).unwrap();
    assert_eq!((pair.focused.get(), pair.other.get()), (51, 41));
    assert!(notes(&status.replace("41", "51"), pid).is_err());
    assert!(notes(&status.replace("51", "0"), pid).is_err());
    assert!(notes(&status.replace("51", r#""51""#), pid).is_err());
    assert!(notes(&status.replacen("51", "42", 1), pid).is_err());
    assert!(notes(&status.replace(r#""tag":"1""#, r#""tag":"2""#), pid).is_err());
    let rejected = r#"{"version":1,"ok":false,"error":"StaleWindow"}"#;
    assert!(stale(rejected).is_ok());
    assert!(stale(&rejected.replace("StaleWindow", "Disabled")).is_err());
    assert!(stale(status).is_err());
    assert!(stale("").is_err());
}
