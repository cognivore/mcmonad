import Foundation
import MCProcess

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).
// AI-assisted update (the launcher verb and the "ready" phase): model
// claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// The launcher's `awake` verb: `awake 2h`, `Awake: 90`. Recognising the word
/// is the launcher's; what the rest means is awake's to say.
package enum AwakeVerb {
    package static let verb = "awake"

    /// The words after the verb (a length for awake to read, possibly
    /// empty); nil when `query` is not an awake request.
    package static func words(in query: String) -> String? {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first,
              first.lowercased().trimmingCharacters(in: .punctuationCharacters) == verb
        else { return nil }
        return words.dropFirst().joined(separator: " ")
    }
}

/// One line `awake --json` prints: protocol 1, `awake_core::Report` in
/// awake/core. awake decides everything; mcmonad shows these words.
package struct AwakeReport: Decodable, Equatable, Sendable {
    package enum Phase: String, Decodable, Sendable {
        /// `awake check`: a session would start; `line` says for how long
        /// and on what charge.
        case ready
        /// Keeping the Mac awake; `line` says for how long and on what charge.
        case running
        /// The session ended. Report the reason and any request to sleep.
        case ended
        /// Never started: the request or the Mac's state did not allow it.
        case refused
        /// Never started: something it needed failed, such as the lock.
        case failed
    }

    /// Another process keeping the Mac or its display awake.
    package struct Holder: Decodable, Equatable, Sendable {
        package let pid: Int32
        package let process: String
        package let what: String
    }

    let awake: Helper.Version1
    package let phase: Phase
    package let line: String
    package let warning: String?
    package let holders: [Holder]

    var summary: String { warning.map { "\(line) · \($0)" } ?? line }
}

enum AwakeProtocol {
    static func decode(_ line: Data) -> Result<AwakeReport, Helper.ReplyError> {
        Helper.decode(AwakeReport.self, from: line)
    }

    /// Complete nonempty lines, retaining only the unfinished tail.
    static func takeLines(_ buffer: inout Data) -> [Data] {
        guard let last = buffer.lastIndex(of: 0x0A) else { return [] }
        let lines = buffer[..<last].split(separator: 0x0A)
        buffer.removeSubrange(...last)
        return lines
    }
}
