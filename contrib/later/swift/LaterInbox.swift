import Foundation
import MCProcess
import os

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// Why a call to `later` gave no usable answer. Each case says, in words,
/// what was being done; only `verb` (never a note, a title or window text)
/// goes to the log.
enum LaterFault: Error, Equatable, Sendable, CustomStringConvertible {
    /// The `later` mcmonad was built with is not an executable file.
    case missing(cli: String)
    case helper(verb: String, Helper.Failure)
    /// It ran and exited non-zero. `stderr` is the end of what it said:
    /// `later` explains there what failed and what happened to the change.
    case exited(verb: String, status: Helper.Exit.Status, stderr: String)
    case timedOut(verb: String, seconds: Int)
    case malformed(verb: String, Helper.ReplyError)
    case encoding

    var description: String {
        switch self {
        case .missing(let cli):
            return "later is not at \(cli): mcmonad was built with a later that is no longer there; switch home-manager again."
        case .helper(let verb, let reason):
            return "`later \(verb)` failed. \(reason.localizedDescription)"
        case .exited(let verb, let status, let stderr):
            return "`later \(verb)` \(status)" + (stderr.isEmpty ? "" : ": \(stderr)")
        case .timedOut(let verb, let seconds):
            return "`later \(verb)` gave no answer within \(seconds) s and may have done its work. Check the inbox before retrying."
        case .malformed(let verb, let why):
            return "`later \(verb)` answered unexpectedly. \(why) Check the inbox before retrying."
        case .encoding:
            return "Could not encode the save request as JSON. Nothing was sent. Keep your note and try again."
        }
    }

    /// For the log: the kind and the verb, no content.
    var kind: String {
        switch self {
        case .missing: return "missing"
        case .encoding: return "save encoding failed"
        case .helper(let verb, _): return "\(verb) failed"
        case .exited(let verb, let status, _): return "\(verb) \(status)"
        case .timedOut(let verb, _): return "\(verb) timed out"
        case .malformed(let verb, _): return "\(verb) malformed"
        }
    }
}

/// `later`, the inbox's own program (beads-mcmonad), which mcmonad is built
/// with. It owns everything about beads; this runs it, one process per
/// call with a deadline, off the main actor, and reads its protocol-1
/// answers.
struct LaterInbox: Sendable {
    private static let logger = Logger(subsystem: "com.mcmonad.core", category: "Later")

    let cli: String
    /// The longest one call may take. A first call creates the database,
    /// which takes a few seconds; nothing should take this long.
    var deadline: TimeInterval = 30

    /// `later` inside the running bundle, where a build with the inbox puts
    /// it; nil for a build without it.
    static func inBundle(_ bundle: Bundle = .main) -> String? {
        let path = bundle.bundleURL.appendingPathComponent("Contents/Helpers/later").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    // MARK: Operations

    func snapshot() async -> Result<LaterSnapshot, LaterFault> {
        await answer("snapshot")
    }

    func save(_ request: LaterSaveRequest) async -> Result<LaterSaved, LaterFault> {
        guard let data = try? Later.encode(request) else { return .failure(.encoding) }
        return await answer("save", stdin: data)
    }

    func start(_ id: BeadID) async -> Result<LaterStarted, LaterFault> {
        await answer("start", id)
    }

    /// The prompt as plain text.
    func prompt(_ id: BeadID) async -> Result<String, LaterFault> {
        await run("prompt", id).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
    }

    func change(_ change: LaterChange, _ id: BeadID) async -> Result<Void, LaterFault> {
        await run(change.rawValue, id).map { _ in () }
    }

    /// Write the inbox as a page and open it.
    func view() async -> Result<Void, LaterFault> {
        await run("view").map { _ in () }
    }

    private func answer<T: LaterReply>(_ verb: String, _ id: BeadID? = nil, stdin: Data? = nil) async -> Result<T, LaterFault> {
        await run(verb, id, stdin: stdin).flatMap { data in
            Later.decode(T.self, data).mapError { .malformed(verb: verb, $0) }
        }
    }

    // MARK: One process

    /// Derive argv and the diagnostic label from the same verb.
    private func run(_ verb: String, _ id: BeadID? = nil, stdin: Data? = nil) async -> Result<Data, LaterFault> {
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            Self.logger.error("later: CLI missing")
            return .failure(.missing(cli: cli))
        }
        let started = Date()
        let result: Result<Data, LaterFault>
        do {
            let arguments = [verb] + (id.map { [$0.rawValue] } ?? [])
            let child = Helper(cli, arguments, directory: URL(fileURLWithPath: NSHomeDirectory()),
                               input: stdin, diagnostics: true)
            let exit = try await child.run(timeout: deadline)
            if exit.status == .exited(0) {
                result = .success(exit.stdout)
            } else {
                var message = String(decoding: exit.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if message.hasPrefix("later: ") { message.removeFirst("later: ".count) }
                result = .failure(.exited(verb: verb, status: exit.status, stderr: String(message.suffix(600))))
            }
        } catch Helper.Failure.expired {
            result = .failure(.timedOut(verb: verb, seconds: Int(deadline)))
        } catch {
            result = .failure(.helper(verb: verb, error))
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        switch result {
        case .success: Self.logger.info("later: \(verb, privacy: .public) ok in \(ms) ms")
        case .failure(let f): Self.logger.error("later: \(f.kind, privacy: .public) after \(ms) ms")
        }
        return result
    }
}
