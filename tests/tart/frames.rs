//! A black-box oracle for the default ThreeColMid layout on our 1920×1080
//! guest. Observe System Events directly, independent of the daemon's logs.

use crate::guest::{wait, Failure, Guest, Run};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum App {
    Terminal,
    TextEdit,
    Finder,
}

impl App {
    fn window(self) -> &'static str {
        match self {
            Self::Terminal => r#"window 1 of process "Terminal""#,
            Self::TextEdit => r#"window 1 of process "TextEdit""#,
            Self::Finder => r#"window "mcmonad-folder" of process "Finder""#,
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub enum Slot {
    Full,
    Left,
    Middle,
    Right,
    Wide,
    Parked,
}

#[derive(Debug, Clone, Copy)]
struct Frame {
    x: i64,
    y: i64,
    w: i64,
    h: i64,
}

impl Frame {
    fn read<'a>(fields: &mut impl Iterator<Item = &'a str>) -> Run<Self> {
        let mut point = || {
            fields
                .next()
                .and_then(|s| s.parse::<i32>().ok())
                .map(i64::from)
                .ok_or(Failure::Setup("System Events did not return four integral frame coordinates."))
        };
        let frame = Self { x: point()?, y: point()?, w: point()?, h: point()? };
        if frame.w < 1 || frame.h < 1 {
            return Err(Failure::Setup("A guest window had no measurable area."));
        }
        Ok(frame)
    }

    fn fits(self, slot: Slot) -> bool {
        let (x, width) = match slot {
            Slot::Parked => {
                let visible_x = (self.x + self.w).min(1920) - self.x.max(0);
                let visible_y = (self.y + self.h).min(1080) - self.y.max(0);
                return visible_x <= 2 || visible_y <= 2;
            }
            Slot::Full => (0, 1920),
            Slot::Left => (0, 640),
            Slot::Middle => (640, 640),
            Slot::Right => (1280, 640),
            Slot::Wide => (640, 1280),
        };
        // Terminal rounds to whole character cells. The menu bar and Dock
        // take part of the vertical span, but the tile must nearly fill it.
        (self.x - x).abs() <= 2
            && (self.w - width).abs() <= 12
            && (0..=60).contains(&self.y)
            && (940..=1080).contains(&(self.y + self.h))
    }
}

fn difference(raw: &str, focus: Option<App>, slots: &[(App, Slot)]) -> Run<Option<String>> {
    let mut fields = raw.split(", ");
    let front = match fields.next() {
        Some("Terminal") => Some(App::Terminal),
        Some("TextEdit") => Some(App::TextEdit),
        Some("Finder") => Some(App::Finder),
        _ => None,
    };
    for &(app, slot) in slots {
        let frame = Frame::read(&mut fields)?;
        if !frame.fits(slot) {
            return Ok(Some(format!("{app:?} expected {slot:?}, observed {frame:?}")));
        }
    }
    if fields.next().is_some() {
        return Err(Failure::Setup("Extra fields in the observed window list."));
    }
    Ok(focus.filter(|_| focus != front).map(|want| format!("focus expected {want:?}, observed {front:?}")))
}

pub fn expect(guest: &Guest, label: &'static str, focus: Option<App>, slots: &[(App, Slot)]) -> Run<()> {
    let mut query = String::from("get {name of first process whose frontmost is true");
    for (app, _) in slots {
        let w = app.window();
        query.push_str(&format!(", position of {w}, size of {w}"));
    }
    query.push('}');
    wait(label, 12, || difference(&guest.ui(&query)?, focus, slots))?;
    eprintln!("PASS {label}");
    Ok(())
}

#[test]
fn rejects_visible_slivers_stale_focus_and_missing_frames() {
    use App::*;
    use Slot::*;
    let slots = [(TextEdit, Full), (Terminal, Parked)];
    let ok = "TextEdit, 0, 30, 1920, 990, 1918, 980, 640, 990";
    assert!(matches!(difference(ok, Some(TextEdit), &slots), Ok(None)));
    assert!(matches!(difference(ok, Some(Terminal), &slots), Ok(Some(_))));
    assert!(matches!(difference(&ok.replace("1918", "1917"), None, &slots), Ok(Some(_))));
    assert!(difference("TextEdit, 0, 30, 1920", None, &slots).is_err());
    assert!(difference("Terminal, 0, 30, 0, 990", None, &[(Terminal, Parked)]).is_err());
}
