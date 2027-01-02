import CoreGraphics
import Foundation

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

// The launcher's side of the "later" inbox. Everything about beads (their
// order, what a saved bead says, the prompt that starts one) is decided by
// `later`, from beads-mcmonad, which mcmonad is built with when the inbox is
// wanted. This file is what the launcher needs to ask it things and show
// its answers: the verb that starts a request, `later`'s protocol 1, the
// rows, and the scale a window is captured at. Nothing here touches a
// process, a file or the screen.

// MARK: - The verb

/// "later …", "todo …" (and dictation's "To do, …", "Later: …").
package enum LaterVerb {
    static let verbs: Set<String> = ["later", "todo", "to-do"]

    /// The words after the verb, for `later` to read (an optional priority
    /// `p0`–`p4`, then the note); nil when `query` is not a later request.
    package static func words(in query: String) -> String? {
        var words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count >= 2, words[0].lowercased() == "to", bare(words[1]) == "do" {
            words.replaceSubrange(0...1, with: ["todo"])
        }
        guard let first = words.first, verbs.contains(bare(first)) else { return nil }
        return words.dropFirst().joined(separator: " ")
    }

    private static func bare(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}

// MARK: - Protocol 1

/// The protocol version this launcher speaks; `later` refuses others, and
/// so does this.
enum LaterProtocol {
    static let version = 1
}

/// A bead's id as `later` gives it. Never made up here.
package struct BeadID: Hashable, Sendable, Codable, CustomStringConvertible {
    let raw: String
    package var description: String { raw }
    init(raw: String) { self.raw = raw }
    package init(from decoder: Decoder) throws { raw = try decoder.singleValueContainer().decode(String.self) }
    package func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }
}

/// A window as the launcher that saw it names it.
enum LaterWindow: Equatable, Sendable, Codable {
    case mac(windowId: UInt32, pid: Int32)
    case wayland(identifier: String)

    private enum Keys: String, CodingKey { case kind, windowId, pid, identifier }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "mac": self = .mac(windowId: try c.decode(UInt32.self, forKey: .windowId), pid: try c.decode(Int32.self, forKey: .pid))
        case "wayland": self = .wayland(identifier: try c.decode(String.self, forKey: .identifier))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown window kind \(other)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .mac(let id, let pid):
            try c.encode("mac", forKey: .kind)
            try c.encode(id, forKey: .windowId)
            try c.encode(pid, forKey: .pid)
        case .wayland(let identifier):
            try c.encode("wayland", forKey: .kind)
            try c.encode(identifier, forKey: .identifier)
        }
    }
}

/// Where a bead was saved from.
package struct LaterOrigin: Decodable, Equatable, Sendable {
    let window: LaterWindow
    let app: String
    let title: String
    let workspace: String?
    let screenshot: String?
    let savedAt: Date
}

enum LaterStanding: String, Decodable, Sendable {
    case started, ready, waiting

    var mark: String {
        switch self {
        case .started: "▸"
        case .ready: "◆"
        case .waiting: "◇"
        }
    }
}

package struct LaterBead: Decodable, Equatable, Sendable {
    let id: BeadID
    package let title: String
    /// bd's status as bd writes it.
    let status: String
    let standing: LaterStanding
    let priority: Int
    let createdAt: Date
    let deferUntil: Date?
    let labels: [String]
    package let origin: LaterOrigin?
    /// The open beads it waits for.
    let waitsFor: [BeadID]
    /// What may be offered for it, as `later` decides from what bd accepts:
    /// "start", "prompt", "putBack", "snooze", "wake", "done".
    let actions: [String]
}

struct LaterUnreadable: Decodable, Equatable, Sendable {
    let index: Int
    let reason: String
}

protocol LaterReply: Decodable {
    var `protocol`: Int { get }
}

/// `later snapshot`: every open bead, in the order to show them.
package struct LaterSnapshot: LaterReply, Equatable, Sendable {
    let `protocol`: Int
    let readAt: Date
    let unreadable: [LaterUnreadable]
    package var unreadableCount: Int { unreadable.count }
    package let beads: [LaterBead]

    package var readyCount: Int { beads.filter { $0.standing == .ready }.count }
    package var startedCount: Int { beads.filter { $0.standing == .started }.count }
    package func bead(_ id: BeadID) -> LaterBead? { beads.first { $0.id == id } }
}

/// `later start`.
struct LaterStarted: LaterReply, Equatable, Sendable {
    let `protocol`: Int
    let id: BeadID
    let prompt: String
    let claimed: Bool
    let origin: LaterOrigin?
}

/// `later save`.
struct LaterSaved: LaterReply, Equatable, Sendable {
    let `protocol`: Int
    let id: BeadID
    let title: String
}

/// The window the launcher was opened over: what a note is about.
package struct LaterSource: Equatable, Sendable, Encodable {
    let window: LaterWindow
    let app: String
    let title: String
    let workspace: String?

    var name: String { title.isEmpty ? app : "\(app) — \(title)" }
}

/// What `later save` reads on stdin.
struct LaterSaveRequest: Encodable, Equatable, Sendable {
    let `protocol` = LaterProtocol.version
    let words: String
    let source: LaterSource?
    /// A picture the launcher wrote; `later` moves it into the inbox.
    let screenshot: String?
    let text: String?
    let missing: [String]
}

/// `later`'s answer did not parse, or is of another protocol version.
struct LaterDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    let description: String
}

extension Later {
    /// Decode one of `later`'s answers, checking its protocol version.
    static func decode<T: LaterReply>(_ type: T.Type, _ data: Data) -> Result<T, LaterDecodeError> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let s = try d.singleValueContainer().decode(String.self)
            guard let date = Date.iso(s) else {
                throw DecodingError.dataCorruptedError(in: try d.singleValueContainer(), debugDescription: "not a timestamp: \(s)")
            }
            return date
        }
        let value: T
        do {
            value = try decoder.decode(T.self, from: data)
        } catch {
            let head = String(decoding: data.prefix(200), as: UTF8.self)
            return .failure(LaterDecodeError(description: "expected \(T.self); got “\(head)” (\(error))"))
        }
        guard value.protocol == LaterProtocol.version else {
            return .failure(LaterDecodeError(description: "later answered protocol \(value.protocol); mcmonad speaks \(LaterProtocol.version): build them together"))
        }
        return .success(value)
    }

    static func encode(_ request: LaterSaveRequest) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings, integers and optionals of them: encoding cannot fail.
        return (try? encoder.encode(request)) ?? Data("{}".utf8)
    }
}

// MARK: - Rows

/// A change always targets one bead and uses a known CLI verb.
package enum LaterChange: String, Sendable {
    case snooze, wake, done
    case putBack = "put-back"
}

/// What the launcher's rows do.
package enum LaterAction: Equatable, Sendable {
    /// Save, with the words after the verb.
    case save(String)
    /// Switch to the Later list.
    case browse
    /// Write the inbox as a page and open it.
    case openView
    /// Show one bead's actions.
    case open(BeadID)
    case start(BeadID)
    case copyPrompt(BeadID)
    case openScreenshot(BeadID)
    case change(LaterChange, BeadID)
}

/// A launcher row, before the launcher turns it into one of its own.
package struct LaterRow: Equatable, Sendable {
    package let title: String
    package let detail: String?
    package let action: LaterAction
    package let haystack: String
    package let symbol: String
}

package enum Later {
    /// The CLI's name on PATH, in text for people.
    package static let cliName = "later"

    package static func saveRow(words: String, source: LaterSource?, snapshot: LaterSnapshot?) -> LaterRow {
        let title: String, detail: String
        if let source {
            title = words.isEmpty ? "Save “\(clip(source.name, 120))” for later"
                : "Save for later: “\(words)” — with \(clip(source.name, 60))"
            detail = "a screenshot and the window's text are saved with it, on this Mac"
        } else {
            guard !words.isEmpty else { return browseRow(snapshot: snapshot, haystack: "") }
            title = "Save for later: “\(words)”"
            detail = "no window was focused: the note alone is saved"
        }
        return LaterRow(title: title, detail: detail, action: .save(words), haystack: "", symbol: "tray.and.arrow.down")
    }

    package static func browseRow(snapshot: LaterSnapshot?, haystack: String = "later todo inbox beads saved") -> LaterRow {
        let title = snapshot.map { "Later — \($0.readyCount) ready, \($0.startedCount) started, \($0.beads.count) open" }
            ?? "Later — the saved-for-later inbox"
        return LaterRow(title: title, detail: nil, action: .browse, haystack: haystack, symbol: "tray.full")
    }

    package static let viewRow = LaterRow(title: "Open the inbox as a page: its graph, screenshots and everything saved",
                                  detail: nil, action: .openView, haystack: "later graph view page",
                                  symbol: "point.3.connected.trianglepath.dotted")

    package static func beadRow(_ bead: LaterBead, now: Date) -> LaterRow {
        var bits = ["\(bead.id)", "P\(bead.priority)", standingLabel(bead, now: now)]
        if let o = bead.origin {
            bits.append(o.title.isEmpty ? o.app : "\(o.app) — \(clip(o.title, 48))")
            if let ws = o.workspace { bits.append("ws \(ws)") }
        }
        bits.append(age(from: bead.createdAt, to: now))
        let haystack = ([bead.title, bead.id.raw] + bead.labels + [bead.origin?.app ?? "", bead.origin?.title ?? ""])
            .joined(separator: " ").lowercased()
        return LaterRow(title: "\(bead.standing.mark) \(bead.title)", detail: bits.joined(separator: " · "),
                        action: .open(bead.id), haystack: haystack, symbol: "tray.full")
    }

    package static func beadRows(_ snapshot: LaterSnapshot, now: Date) -> [LaterRow] {
        snapshot.beads.map { beadRow($0, now: now) }
    }

    /// The actions `later` allows on one bead, as rows; opening its
    /// screenshot is the launcher's own. `originAlive`: its window is still
    /// open. An action this launcher does not know is left out.
    package static func actionRows(_ bead: LaterBead, originAlive: Bool) -> [LaterRow] {
        let id = bead.id
        func row(_ title: String, _ action: LaterAction, _ symbol: String, detail: String? = nil) -> LaterRow {
            LaterRow(title: title, detail: detail, action: action, haystack: "", symbol: symbol)
        }
        return bead.actions.flatMap { action -> [LaterRow] in
            switch action {
            case "start":
                let goTo = bead.origin.map { o in
                    originAlive ? ", and go back to \(o.title.isEmpty ? o.app : clip(o.title, 60))"
                        : (o.workspace.map { ", and go to workspace \($0) (its window has closed)" } ?? "")
                } ?? ""
                let verb = bead.standing == .started ? "Continue" : "Start"
                return [row("\(verb): copy the prompt\(goTo)", .start(id), "play.circle",
                            detail: "marks \(id) started; paste the prompt where the work is done")]
            case "prompt":
                return [row("Copy the prompt only", .copyPrompt(id), "doc.on.clipboard")]
                    + (bead.origin?.screenshot == nil ? [] : [row("Open the screenshot", .openScreenshot(id), "photo")])
            case "putBack": return [row("Put it back: not started after all", .change(.putBack, id), "arrow.uturn.backward")]
            case "snooze":  return [row("Snooze until tomorrow", .change(.snooze, id), "moon.zzz",
                                        detail: "hidden from ready until then")]
            case "wake":    return [row("Wake it: ready again now", .change(.wake, id), "sun.max")]
            case "done":    return [row("Done: close \(id)", .change(.done, id), "checkmark.circle")]
            default:        return []
            }
        }
    }

    private static func standingLabel(_ bead: LaterBead, now: Date) -> String {
        switch bead.standing {
        case .started: return "started"
        case .ready: return "ready"
        case .waiting:
            if let until = bead.deferUntil, until > now { return "snoozed, back in " + span(from: now, to: until) }
            return bead.waitsFor.isEmpty ? bead.status : "blocked"
        }
    }

    // MARK: Small pure helpers

    static func clip(_ s: String, _ limit: Int) -> String {
        s.count <= limit ? s : String(s.prefix(limit)) + "…"
    }

    static func age(from: Date, to now: Date) -> String {
        now.timeIntervalSince(from) < 60 ? "just now" : span(from: from, to: now) + " ago"
    }

    /// A duration in the largest whole unit, at least a minute.
    static func span(from: Date, to: Date) -> String {
        let s = max(60, Int(to.timeIntervalSince(from)))
        switch s {
        case ..<3600: return "\(s / 60) min"
        case ..<86_400: return "\(s / 3600) h"
        default: return "\(s / 86_400) d"
        }
    }
}

extension Date {
    /// RFC 3339, with or without fractional seconds, as `later` writes it.
    static func iso(_ s: String) -> Date? {
        if let d = try? Date(s, strategy: .iso8601) { return d }
        return try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
