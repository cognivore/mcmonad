//! Additional live desktop cases. Begin on workspace 1 after the shared
//! restart checks. Finder is alone on workspace 2 throughout.

use crate::frames::{expect, App::*, Slot::*};
use crate::guest::{wait, Failure, Guest, Run};
use crate::Action::{CloseFocused, FocusNext, ViewOne, ViewTwo};

pub fn exercise(guest: &Guest) -> Run<()> {
    fullscreen(guest)?;
    documents_and_settings(guest)?;
    constrained_window(guest)
}

fn fullscreen(guest: &Guest) -> Run<()> {
    let attribute = r#"value of attribute "AXFullScreen" of window 1 of process "Terminal""#;
    let set = |enabled| {
        guest.ui(&format!("set {attribute} to {enabled}"))?;
        wait("Terminal native fullscreen state", 15, || {
            let actual = guest.ui(&format!("get {attribute}"))?;
            Ok((actual != enabled).then(|| "the previous fullscreen state".into()))
        })
    };
    set("true")?;
    expect(
        guest,
        "Terminal occupies its native fullscreen Space",
        Some(Terminal),
        &[(Terminal, Fullscreen)],
    )?;
    set("false")?;
    expect(
        guest,
        "leaving fullscreen restores the tiles and re-parks Finder",
        Some(Terminal),
        &[(Terminal, Left), (TextEdit, Wide), (Finder, Parked)],
    )
}

fn documents_and_settings(guest: &Guest) -> Run<()> {
    // Make the insertion point explicit. Opening a file in a background
    // application can first activate that application's previous document.
    guest.press(FocusNext)?;
    expect(
        guest,
        "TextEdit owns focus before opening another document",
        Some(TextEdit),
        &[(Terminal, Left), (OriginalNote, Wide), (Finder, Parked)],
    )?;
    guest.ui(r#"keystroke "," using command down"#)?;
    expect(
        guest,
        "TextEdit settings float above the original document",
        Some(TextEdit),
        &[(TextEdit, Compact), (OriginalNote, Wide), (Terminal, Left), (Finder, Parked)],
    )?;
    guest.ui(r#"keystroke "w" using command down"#)?;
    expect(
        guest,
        "closing settings returns to the original document",
        Some(TextEdit),
        &[(TextEdit, Wide), (Terminal, Left), (Finder, Parked)],
    )?;
    let process = || {
        guest
            .ui(r#"get unix id of process "TextEdit""#)?
            .parse::<std::num::NonZeroU32>()
            .map_err(|_| Failure::Setup("TextEdit did not report a positive process ID."))
    };
    let original = process()?;
    guest.exec("Creating a second blank note", &["touch", "/tmp/mcmonad-second.txt"])?;
    guest.exec("Opening another TextEdit window", &["open", "-a", "TextEdit", "/tmp/mcmonad-second.txt"])?;
    wait("two TextEdit windows in the original process", 12, || {
        let count = guest.ui(r#"count windows of process "TextEdit""#)?;
        let title = guest.ui(r#"name of window 1 of process "TextEdit""#)?;
        Ok((process()? != original || count != "2" || !title.starts_with("mcmonad-second"))
            .then(|| "the second document was not active in the original process".into()))
    })?;
    expect(
        guest,
        "two windows in one TextEdit process retain separate tiles",
        Some(TextEdit),
        &[(Terminal, Middle), (SecondNote, Left), (OriginalNote, Right), (Finder, Parked)],
    )?;
    crate::control::exercise(guest, original)?;
    // Use McMonad's native focus query and close path on two siblings.
    guest.press(CloseFocused)?;
    wait("only the first TextEdit window", 12, || {
        let count = guest.ui(r#"count windows of process "TextEdit""#)?;
        Ok((process()? != original || count != "1")
            .then(|| "the original process and window count changed".into()))
    })?;
    expect(
        guest,
        "Option-Shift-C closes only the second document of the same process",
        None,
        &[(Terminal, Left), (OriginalNote, Wide), (Finder, Parked)],
    )
}

fn constrained_window(guest: &Guest) -> Run<()> {
    guest.exec("Opening Calculator", &["open", "-a", "Calculator"])?;
    expect(
        guest,
        "Calculator keeps a compact native frame without displacing tiles",
        Some(Calculator),
        &[(Terminal, Left), (TextEdit, Wide), (Calculator, Compact)],
    )?;
    let initial = Calculator.frame(guest)?;
    guest.press(ViewTwo)?;
    expect(
        guest,
        "Calculator parks with the tiled windows",
        Some(Finder),
        &[(Calculator, Parked), (Terminal, Parked), (TextEdit, Parked), (Finder, Full)],
    )?;
    guest.press(ViewOne)?;
    expect(
        guest,
        "Calculator returns to its exact position and size",
        Some(Calculator),
        &[(Terminal, Left), (TextEdit, Wide), (Calculator, Unchanged(initial)), (Finder, Parked)],
    )
}
