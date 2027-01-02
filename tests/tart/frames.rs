//! Observe the 1920×1080 guest through System Events, independently of
//! the layout code and the daemon's logs.

use crate::guest::{wait, Failure, Guest, Run};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum App {
    Terminal,
    PreviousTerminal,
    Ghostty,
    TextEdit,
    OriginalNote,
    SecondNote,
    Finder,
    Calculator,
}

impl App {
    fn window(self) -> &'static str {
        match self {
            Self::Terminal => r#"window 1 of process "Terminal""#,
            Self::PreviousTerminal => r#"window 2 of process "Terminal""#,
            Self::Ghostty => {
                r#"window 1 of (first process whose bundle identifier is "com.mitchellh.ghostty")"#
            }
            Self::TextEdit => r#"window 1 of process "TextEdit""#,
            Self::OriginalNote => {
                r#"(first window of process "TextEdit" whose name starts with "mcmonad-note")"#
            }
            Self::SecondNote => {
                r#"(first window of process "TextEdit" whose name starts with "mcmonad-second")"#
            }
            Self::Finder => r#"window "mcmonad-folder" of process "Finder""#,
            Self::Calculator => r#"window 1 of process "Calculator""#,
        }
    }

    // Hold the observer still until AX confirms the document has come
    // back. Otherwise a quick repair can hide the initial escape.
    pub fn pull_onto_screen(self, guest: &Guest) -> Run<()> {
        guest.while_paused(crate::CORE, || {
            guest.ui(&format!("set position of {} to {{80, 40}}", self.window()))?;
            wait("the document to move back onto the screen", 2, || {
                let frame = self.frame(guest)?;
                eprintln!("Induced escape observed {frame:?}");
                Ok(frame.fits(Slot::Parked).then(|| format!("still parked at {frame:?}")))
            })
        })
    }

    pub fn frame(self, guest: &Guest) -> Run<Frame> {
        let window = self.window();
        let raw = guest.ui(&format!("get {{position of {window}, size of {window}}}"))?;
        Frame::read(&mut raw.split(", "))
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
    Master,
    Stack,
    StackTop,
    StackBottom,
    Fullscreen,
    Compact,
    Unchanged(Frame),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Frame {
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
            Slot::Master => (0, 960),
            Slot::Stack | Slot::StackTop | Slot::StackBottom => (960, 960),
            Slot::Fullscreen => return (self.x, self.y, self.w, self.h) == (0, 0, 1920, 1080),
            Slot::Compact => {
                return self.x >= 0
                    && self.y >= 0
                    && self.w < 720
                    && self.h < 900
                    && self.x + self.w <= 1920
                    && self.y + self.h <= 1080
            }
            Slot::Unchanged(frame) => return self == frame,
        };
        // Terminal rounds to whole character cells. The menu bar and Dock
        // take part of the vertical span, but the tile must nearly fill it.
        (self.x - x).abs() <= 2
            && (self.w - width).abs() <= 12
            && match slot {
                Slot::StackTop => (0..=60).contains(&self.y) && (470..=570).contains(&(self.y + self.h)),
                Slot::StackBottom => {
                    (470..=570).contains(&self.y) && (940..=1080).contains(&(self.y + self.h))
                }
                _ => (0..=60).contains(&self.y) && (940..=1080).contains(&(self.y + self.h)),
            }
    }
}

fn difference(raw: &str, focus: Option<App>, slots: &[(App, Slot)]) -> Run<Option<String>> {
    let mut fields = raw.split(", ");
    let front = match fields.next() {
        Some("Terminal") => Some(App::Terminal),
        Some("Ghostty" | "ghostty") => Some(App::Ghostty),
        Some("TextEdit") => Some(App::TextEdit),
        Some("Finder") => Some(App::Finder),
        Some("Calculator") => Some(App::Calculator),
        _ => None,
    };
    let (mut upper_end, mut lower_start) = (None, None);
    for &(app, slot) in slots {
        let frame = Frame::read(&mut fields)?;
        if !frame.fits(slot) {
            return Ok(Some(format!("{app:?} expected {slot:?}, observed {frame:?}")));
        }
        match slot {
            Slot::StackTop => upper_end = Some(frame.y + frame.h),
            Slot::StackBottom => lower_start = Some(frame.y),
            _ => (),
        }
    }
    if let (Some(end), Some(start)) = (upper_end, lower_start) {
        if (end - start).abs() > 20 {
            return Ok(Some(format!("stack split at {end} and {start}")));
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

#[test]
fn tall_requires_halves_and_a_single_right_column_split() {
    use App::*;
    use Slot::*;
    let halves = [(TextEdit, Master), (Terminal, Stack)];
    let two = "TextEdit, 0, 30, 960, 959, 960, 30, 959, 960";
    assert!(matches!(difference(two, Some(TextEdit), &halves), Ok(None)));
    assert!(matches!(difference(&two.replace("960", "640"), None, &halves), Ok(Some(_))));
    let three = [(Finder, Master), (Terminal, StackTop), (TextEdit, StackBottom)];
    let ok = "Finder, 0, 30, 960, 959, 960, 30, 959, 480, 960, 510, 960, 479";
    assert!(matches!(difference(ok, Some(Finder), &three), Ok(None)));
    assert!(matches!(difference(&ok.replace("510", "550"), None, &three), Ok(Some(_))));
    assert!(matches!(difference(&ok.replace("480", "960"), None, &three), Ok(Some(_))));
}
