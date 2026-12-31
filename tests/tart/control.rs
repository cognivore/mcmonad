//! Exercise the installed client against the guest's own query socket.
//! The two named documents share one PID, so focus and PID alone cannot
//! identify the window we move.

use crate::frames::{expect, App::*, Slot::*};
use crate::guest::{run, wait, Failure, Guest, Run};
use crate::{app_pid, restart, Action::FocusNext, BRAIN, CORE};
use std::num::NonZeroU32;

const CLIENT: &str = "/Applications/MCMonad.app/Contents/MacOS/mcmonadctl";

#[derive(Debug, PartialEq)]
struct Notes {
    focused: NonZeroU32,
    other: NonZeroU32,
}

fn receipt(reply: &str, pid: NonZeroU32) -> Run<(Notes, Option<String>)> {
    // Read the IDs and revision together. Keep the JSON types of IDs so
    // that a quoted number cannot pass as a window number.
    let fields = run(
        "Reading the workspace control receipt",
        "4",
        &[
            "jq",
            "-rs",
            "--argjson",
            "pid",
            &pid.to_string(),
            r#"select(length == 1) | .[0] | select(.version == 1 and .ok == true)
               | ((.revision | strings
                  | select(test("\\A[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\\z"))) // "-") as $revision
               | .state | select(.current == "1" and .focused.pid == $pid)
               | $revision, ((.focused.windowId, (.workspaces[] | select(.tag == "1")
                 | .windows[] | select(.pid == $pid) | .windowId)) | @json)"#,
        ],
        Some(reply.as_bytes()),
    )?;
    let mut fields = fields.lines();
    let revision = fields.next().filter(|value| *value != "-").map(str::to_owned);
    let mut ids = fields.map(str::parse::<NonZeroU32>);
    match (ids.next(), ids.next(), ids.next(), ids.next()) {
        (_, _, _, Some(_)) => Err(Failure::Setup("TextEdit still has a third managed window.")),
        (Some(Ok(focused)), Some(Ok(a)), Some(Ok(b)), None) if a != b && (focused == a || focused == b) => {
            Ok((Notes { focused, other: if focused == a { b } else { a } }, revision))
        }
        _ => Err(Failure::Setup(
            "Expected two distinct TextEdit windows on workspace 1 with one of them focused.",
        )),
    }
}

fn guarded_revision(reply: &str, pid: NonZeroU32, expected: &Notes) -> Run<String> {
    let (pair, revision) = receipt(reply, pid)?;
    if pair != *expected {
        return Err(Failure::Setup(
            "Guarded status disagreed with the expected pair of documents or their focus.",
        ));
    }
    revision.ok_or(Failure::Setup("Guarded status requires a valid layout revision UUID."))
}

fn stale(reply: &str, expected: &str) -> Run<()> {
    let check = r#"length == 1 and (.[0] | .version == 1 and .ok == false and .error == $expected)"#;
    let args = ["jq", "-es", "--arg", "expected", expected, check];
    run("Verifying the exact stale request rejection", "4", &args, Some(reply.as_bytes())).map(drop)
}

pub fn exercise(guest: &Guest, pid: NonZeroU32) -> Run<()> {
    let status = || {
        let reply = guest.exec("Reading enabled workspace control status", &[CLIENT, "status"])?;
        receipt(&reply, pid).map(|(pair, _)| pair)
    };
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

    stale(&guest.rejected("Submitting a stale source workspace", &shift("2", "3"))?, "StaleWindow")?;
    let home = [(Terminal, Middle), (SecondNote, Left), (OriginalNote, Right), (Finder, Parked)];
    expect(
        guest,
        "workspace control rejects a stale source without moving either note",
        Some(TextEdit),
        &home,
    )?;

    let read_guard = |expected: &Notes| {
        let reply = guest.exec("Reading the current layout revision", &[CLIENT, "status", "--guarded"])?;
        guarded_revision(&reply, pid, expected)
    };
    let guarded = |rev| [CLIENT, "shift", &window, &owner, "1", "3", "--if-current", rev];
    let refuse = |rev| stale(&guest.rejected("Replaying a stale shift", &guarded(rev))?, "StaleRevision");
    let parked = [(Terminal, Left), (OriginalNote, Wide), (SecondNote, Parked), (Finder, Parked)];
    let revision = read_guard(&reversed)?;
    guest.exec("Moving the second document with its current revision", &guarded(&revision))?;
    expect(guest, "workspace control parks only the selected TextEdit document", Some(TextEdit), &parked)?;
    SecondNote.pull_onto_screen(guest)?;
    expect(guest, "an escaped document returns to parking", Some(TextEdit), &parked)?;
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
    // The ID, PID and source match again. Only the revision is stale.
    refuse(&revision)?;
    expect(guest, "workspace control restores both documents and Terminal", Some(TextEdit), &home)?;
    front_document("mcmonad-second")?;

    // Both notes are back. Drop the reply to a fresh request for the same
    // document, then have a second client reverse the move.
    let current = read_guard(&initial)?;
    let pair = || -> Run<_> { Ok((app_pid(guest, CORE)?, app_pid(guest, BRAIN)?)) };
    let before = pair()?;
    guest.disconnect(&guarded(&current)[1..])?;
    expect(guest, "the move takes effect after the client disconnects", Some(TextEdit), &parked)?;
    guest.exec("Having a second client restore the note", &shift("3", "1"))?;
    refuse(&current)?;
    expect(guest, "a retry cannot undo the second client's move", Some(TextEdit), &home)?;
    if pair()? != before {
        return Err(Failure::Setup("The disconnected client caused a process restart."));
    }

    // A revision that was current immediately before a restart must also expire.
    let previous = read_guard(&initial)?;
    restart(guest, "Swift daemon after lost reply", CORE)?;
    restart(guest, "Haskell brain after lost reply", BRAIN)?;
    refuse(&current)?;
    refuse(&previous)?;
    expect(guest, "both restarts keep both documents and reject old revisions", Some(TextEdit), &home)?;
    front_document("mcmonad-second")?;
    read_guard(&initial)?;
    Ok(())
}

#[test]
fn select_exactly_two_real_ids_and_only_the_expected_rejection() {
    let pid = NonZeroU32::new(7).unwrap();
    let status = r#"{"version":1,"ok":true,"state":{"current":"1","focused":{"windowId":51,"pid":7},
        "workspaces":[{"tag":"3","screen":null,"windows":[]},{"tag":"1","screen":0,"windows":[
          {"windowId":41,"pid":7},{"windowId":42,"pid":9},{"windowId":51,"pid":7}]}]}}"#;
    let (pair, revision) = receipt(status, pid).unwrap();
    assert_eq!(revision, None);
    assert_eq!((pair.focused.get(), pair.other.get()), (51, 41));
    assert!(receipt(&status.replace("41", "51"), pid).is_err());
    assert!(receipt(&status.replace("51", "0"), pid).is_err());
    assert!(receipt(&status.replace("51", r#""51""#), pid).is_err());
    assert!(receipt(&status.replacen("51", "42", 1), pid).is_err());
    assert!(receipt(&status.replace(r#""tag":"1""#, r#""tag":"2""#), pid).is_err());

    let uuid = "00112233-4455-4677-8899-aabbccDDeeFF";
    let guarded = status.replacen('{', &format!(r#"{{"revision":"{uuid}","#), 1);
    assert_eq!(guarded_revision(&guarded, pid, &pair).unwrap(), uuid);
    assert!(guarded_revision(status, pid, &pair).is_err());
    for bad in ["null", "42", r#""invalid""#] {
        assert!(guarded_revision(&guarded.replace(&format!(r#""{uuid}""#), bad), pid, &pair).is_err());
    }
    assert!(guarded_revision(&guarded.replacen("51", "41", 1), pid, &pair).is_err());
    assert!(guarded_revision(&guarded.replace("41", "99"), pid, &pair).is_err());
    assert!(guarded_revision(&format!("{guarded}\n{guarded}"), pid, &pair).is_err());

    let rejected = r#"{"version":1,"ok":false,"error":"StaleWindow"}"#;
    assert!(stale(rejected, "StaleWindow").is_ok());
    assert!(stale(&rejected.replace("StaleWindow", "Disabled"), "StaleWindow").is_err());
    assert!(stale(status, "StaleWindow").is_err());
    assert!(stale("", "StaleWindow").is_err());
    assert!(stale(rejected, "StaleRevision").is_err());
    assert!(stale(&rejected.replace("StaleWindow", "StaleRevision"), "StaleRevision").is_ok());
}
