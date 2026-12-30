import Foundation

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
        /// Over; `line` says why and whether the Mac goes to sleep.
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

    let awake: Int
    package let phase: Phase
    package let line: String
    package let warning: String?
    package let holders: [Holder]
}

/// Why a line from `awake` was not a report this mcmonad can show.
enum AwakeDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    case version(Int)
    case malformed(String)

    var description: String {
        switch self {
        case .version(let v): return "protocol \(v), not \(AwakeProtocol.version)"
        case .malformed(let why): return why
        }
    }
}

enum AwakeProtocol {
    static let version = 1

    /// A report of exactly this protocol version, or why not.
    static func decode(_ line: Data) -> Result<AwakeReport, AwakeDecodeError> {
        struct Tag: Decodable { let awake: Int }
        let decoder = JSONDecoder()
        guard let tag = try? decoder.decode(Tag.self, from: line) else {
            return .failure(.malformed("not a line of awake's protocol"))
        }
        guard tag.awake == version else { return .failure(.version(tag.awake)) }
        do {
            return .success(try decoder.decode(AwakeReport.self, from: line))
        } catch {
            return .failure(.malformed("a protocol-1 line that does not decode: \(error)"))
        }
    }

    /// Complete lines out of `buffer`, leaving any unfinished one in it.
    static func takeLines(_ buffer: inout Data) -> [Data] {
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            if !line.isEmpty { lines.append(Data(line)) }
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        return lines
    }
}
