import Foundation

/// Choose one ordinary window command without keeping the rest of the menu
/// or asking other applications for shortcuts on unrelated items. A tie goes
/// to the first item, even if a later item has the same title.
struct NewWindowCommand<Element> {
    private enum Match: Int { case direct, submenu, profile, named, document }
    private var best: (rank: Match, element: Element)?
    var selection: Element? { best?.element }

    mutating func consider(_ item: Element, title: String, parent: String?, commandN: @autoclosure () -> Bool) {
        func plain(_ name: String) -> String {
            name.lowercased().trimmingCharacters(in: [" ", "…", "."])
        }
        let rank: Match
        switch (parent.map(plain), plain(title)) {
        case (nil, "new window"): rank = .direct
        case ("new", "window"), ("new", "new window"): rank = .submenu
        // Terminal has one New Window command per profile.
        case ("new window", _) where commandN(): rank = .profile
        case (nil, "new"), (nil, "new document"):
            guard commandN() else { return }
            rank = .document
        case (nil, let name):
            // "New Finder Window" qualifies. Private browsing is a separate choice.
            let words = name.split(separator: " ")
            guard words.count == 3, words[0] == "new", words[2] == "window",
                  !["private", "incognito", "inprivate", "guest", "tor"].contains(words[1]) else { return }
            rank = .named
        default: return
        }
        if let best, best.rank.rawValue <= rank.rawValue { return }
        best = (rank, item)
    }
}
