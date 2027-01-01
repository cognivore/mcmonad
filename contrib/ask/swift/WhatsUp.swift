import Foundation

/// "What's up": one terse sentence per present workspace, each with the
/// evidence the model used, so the user can see why the summary should be
/// believed. Pure; the shared machinery is in `Ask`.
package enum WhatsUp {
    /// The phrases that ask it, typed or spoken. Trailing punctuation and a
    /// continuation ("what's up on my desks") are fine.
    private static let triggers = ["what's up", "whats up", "what is up", "sup"]

    package static func matches(_ text: String) -> Bool {
        let core = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "?!."))
            .trimmingCharacters(in: .whitespaces)
        return triggers.contains { core == $0 || core.hasPrefix($0 + " ") }
    }

    package static let question = "What's up on every workspace?"

    /// The instruction carries the gist of the user's caveman style — terse,
    /// substance only, structured — not the whole skill.
    static let systemPrompt = """
    You summarise a tiling window manager's workspaces on macOS. You receive a JSON manifold: every \
    workspace that has windows (its tag, whether it is on screen right now) and each window on it \
    (numeric id, app, title, whether it is focused, and — when available — text recognised from the \
    window's pixels). For EVERY workspace in the manifold answer with its tag, a summary of what is \
    going on there, and a reason: the evidence (title words or fragments of recognised text) that \
    makes the summary right. Summary and reason are at most one sentence each. Skip no workspace, \
    invent none, use only tags from the manifold.
    Style: caveman. Terse like smart caveman; all substance stays, only fluff dies. Drop articles, \
    filler, hedging, pleasantries. Fragments fine. Never add words to sound caveman. Structured \
    output only.
    """

    /// The structured-output contract. `tag` is the workspace tag from the manifold.
    static let schemaJSON = #"""
    {"type":"object","properties":{"workspaces":{"type":"array","items":{"type":"object","properties":{"tag":{"type":"string"},"summary":{"type":"string"},"reason":{"type":"string"}},"required":["tag","summary","reason"],"additionalProperties":false}}},"required":["workspaces"],"additionalProperties":false}
    """#

    package struct Summary: Equatable, Sendable {
        let tag: String
        package let summary: String
        package let reason: String
    }

    static func request(for manifold: Ask.Manifold, during burst: MonitoringBurst) -> Ask.Request {
        Ask.Request(scope: .whatsUp(manifold.tags, burst), prompt: Ask.prompt(for: manifold))
    }
}
