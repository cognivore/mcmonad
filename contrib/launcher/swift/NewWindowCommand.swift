import Foundation

/// One command of an application's menus, as far as finding the one that
/// opens a window needs it.
struct MenuCommand: Equatable {
    /// The titles of the submenus it is in, outermost first, without the
    /// menu itself: `["New"]` for File > New > Window.
    let inside: [String]
    let title: String
    /// Its shortcut is Command+N, with no other modifier.
    let isCommandN: Bool
}

/// Which of an application's menu commands opens another ordinary window.
/// Nil when none does: many applications only ever have one window, and
/// Command+N alone proves nothing (a new note, a new chat, a new event).
/// Titles are matched in English.
func newWindowCommand(among commands: [MenuCommand]) -> Int? {
    func plain(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: [" ", "…", "."])
    }
    func first(_ matches: (MenuCommand) -> Bool) -> Int? { commands.firstIndex(where: matches) }
    /// "New Finder Window", but not a private one: that is another thing
    /// to ask for.
    func namesAWindow(_ title: String) -> Bool {
        let words = plain(title).split(separator: " ")
        return words.count == 3 && words[0] == "new" && words[2] == "window"
            && !["private", "incognito", "inprivate", "guest", "tor"].contains(words[1])
    }
    return first { $0.inside.isEmpty && plain($0.title) == "new window" }
        ?? first { $0.inside.map(plain) == ["new"] && ["window", "new window"].contains(plain($0.title)) }
        // Terminal: Shell > New Window > one command per profile.
        ?? first { $0.inside.map(plain) == ["new window"] && $0.isCommandN }
        ?? first { $0.inside.isEmpty && namesAWindow($0.title) }
        // Document applications open a window for each document.
        ?? first { $0.inside.isEmpty && $0.isCommandN && ["new", "new document"].contains(plain($0.title)) }
}
