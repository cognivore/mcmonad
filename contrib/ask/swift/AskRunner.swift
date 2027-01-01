import Foundation
import MCProcess

// AI-assisted update (the SDK route, locked down like laptop-pool's workers;
// a receipt per question in the ledger; no API route; Codex first, Claude
// as fallback): model claude-opus-5-5; reasoning effort unavailable (not
// exposed by the harness).

/// Runs one launcher question to the model and ends in exactly one
/// `Ask.Outcome`. It goes first to Codex (`codex exec`, the Codex SDK's
/// engine, `CodexAccess`) on the user's ChatGPT login, and only when that
/// gives no usable answer (no CLI, a failure, an answer out of shape, its
/// deadline) to Claude Code headless (`claude -p`, the Agent SDK's engine,
/// `ClaudeAccess`) on the user's Claude login. Each streams its transcript
/// back. There is no Messages API route: its tokens cost money the
/// subscriptions already cover. The prompt goes in on stdin and no local
/// session is persisted. This does not control the providers' retention.
/// Every question, answered or not, leaves a receipt in the `AskLedger`,
/// which has no field for text.
@MainActor
protocol AskRunning: AnyObject {
    var onFinished: ((Ask.Outcome) -> Void)? { get set }
    func start(_ request: Ask.Request)
    func cancel()
}

@MainActor
package final class AskRunner: AskRunning {
    /// Text to append to the on-screen transcript, in order.
    package var onTranscript: ((String) -> Void)?
    /// A protocol event worth a dim line in the transcript.
    package var onNote: ((String) -> Void)?
    /// A completed question delivers once. A cancelled question is silent.
    package var onFinished: ((Ask.Outcome) -> Void)?
    /// A CLI is about to start: which, where, and its arguments.
    package var onRoute: ((Ask.Engine, String, [String]) -> Void)?

    private struct Run {
        let id: UUID
        let task: Task<Void, Never>
        let expiry: Task<Void, Never>
        var receipt: Ask.Receipt
        var retention: Ask.Retention?
    }

    private var active: Run?
    private let windowDeadline: TimeInterval

    /// The longest the CLIs may run between them: just under the 120 s
    /// allowed for a window question, so the reason shown is a CLI's
    /// own. Codex may take `codexDeadline` of it; Claude has the rest.
    static let cliBudget: TimeInterval = 115
    static let codexDeadline: TimeInterval = 70

    /// How long `engine` may run, `elapsed` seconds into the question.
    static func cliDeadline(_ engine: Ask.Engine, elapsed: TimeInterval) -> TimeInterval {
        let left = max(cliBudget - elapsed, 1)
        return engine == .codex ? min(codexDeadline, left) : left
    }

    /// Where receipts go and where the settings come from: the real ones,
    /// or a check's.
    private let ledger: AskLedger
    private let loadSettings: () -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem>

    package convenience init(ledger: AskLedger) {
        self.init(ledger: ledger, loadSettings: ClaudeRoutes.loadSettings)
    }

    init(ledger: AskLedger, windowDeadline: TimeInterval = 120,
         loadSettings: @escaping () -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem>) {
        self.windowDeadline = windowDeadline
        self.ledger = ledger
        self.loadSettings = loadSettings
    }

    package func start(_ request: Ask.Request) {
        cancel()
        let runID = UUID()
        let started = ContinuousClock.now
        let receipt = Ask.Receipt(id: String(runID.uuidString.prefix(8)).lowercased(),
                                  kind: request.contract.kind, started: Date())
        let limit = request.contract.kind == .whereIs ? windowDeadline : 180
        let expiry = Task { [weak self] in
            do { try await Task.sleep(until: started.advanced(by: .seconds(limit)), clock: .continuous) }
            catch { return }
            self?.finish(.failed("no answer within \(Int(ceil(limit))) seconds"), runID: runID, end: .timedOut)
        }
        let task = Task { @MainActor [weak self] in
            // Cancelled (or started again) before this body ran: nothing.
            guard let self, permitted(request, runID) else { return }
            let settings: ClaudeAccess.Settings
            switch loadSettings() {
            case .failure(let problem): finish(.unavailable(problem.why), runID: runID); return
            case .success(let s): settings = s
            }
            guard permitted(request, runID) else { return }
            active?.retention = settings.retention
            var failures: [(Ask.Engine, Ask.Outcome)] = []
            for engine in Ask.Engine.allCases {
                guard permitted(request, runID) else { return }
                let began = ContinuousClock.now
                let deadline = Self.cliDeadline(engine, elapsed: started.duration(to: began) / .seconds(1))
                guard let run = await runCLI(engine, request, settings: settings, deadline: deadline, runID: runID),
                      permitted(request, runID) else { return }
                active?.receipt.runs.append(Ask.CLIRun(engine: engine, seconds: began.duration(to: .now) / .seconds(1),
                                                     end: run.timedOut ? .timedOut : Ask.End(run.outcome), facts: run.facts))
                if case .answered = run.outcome {
                    finish(run.outcome, runID: runID)
                    return
                }
                failures.append((engine, run.outcome))
                if engine != Ask.Engine.allCases.last {
                    onTranscript?("\n\n✗ \(engine.rawValue): \(Ask.reason(run.outcome))\n\n")
                }
            }
            finish(Ask.combined(failures), runID: runID)
        }
        active = Run(id: runID, task: task, expiry: expiry, receipt: receipt)
    }

    /// Check again after callbacks and suspensions. A revoked request
    /// cannot touch a successor, including during provider fallback.
    private func permitted(_ request: Ask.Request, _ id: UUID) -> Bool {
        guard active?.id == id else { return false }
        guard request.permitsSend else { cancel(); return false }
        return true
    }

    // MARK: - The CLI routes

    /// How a CLI run ended: its outcome, what its receipt keeps of it, and
    /// whether its own deadline ended it.
    private struct CLIResult: Sendable {
        let outcome: Ask.Outcome
        let facts: Ask.Facts
        var timedOut = false
    }

    /// One run of `engine`'s locked-down CLI; nil when cancelled.
    private func runCLI(_ engine: Ask.Engine, _ request: Ask.Request, settings: ClaudeAccess.Settings,
                        deadline: TimeInterval, runID: UUID) async -> CLIResult? {
        let stop = ContinuousClock.now.advanced(by: .seconds(deadline))
        let env = ProcessInfo.processInfo.environment
        let host = Ask.CLI(inherited: env, home: NSHomeDirectory(), user: env["USER"] ?? NSUserName())
        let candidates = host.candidates(engine)
        let configured = engine == .codex ? settings.codexCLI : settings.cli
        guard let cli = configured ?? candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            return CLIResult(outcome: .unavailable("No \(engine.rawValue) CLI found. Looked in:\n"
                                                   + candidates.joined(separator: "\n")),
                             facts: Ask.Facts(detail: "no-cli"))
        }
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            return CLIResult(outcome: .unavailable("\(cli) is not executable"), facts: Ask.Facts(detail: "not-executable"))
        }
        // An empty private directory: nothing for the CLI to find around it.
        let cwd = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcmonad-ask", isDirectory: true)
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let environment: [String: String]
        let arguments: [String]
        switch engine {
        case .codex:
            guard let files = Self.writeContract(request) else {
                return CLIResult(outcome: .unavailable("could not write Codex's schema and instructions files"),
                                 facts: Ask.Facts(detail: "contract"))
            }
            environment = host.environment
            arguments = CodexAccess.arguments(files: files, cwd: cwd.path)
        case .claude:
            var token: String?
            if let secret = settings.oauthToken {
                let budget = min(ClaudeRoutes.commandDeadline, deadline)
                switch await ClaudeRoutes.fetch(secret, deadline: budget, permits: { request.permitsSend }) {
                case .failure(let problem):
                    return CLIResult(outcome: .unavailable("OAuth token: \(problem.why)"), facts: Ask.Facts(detail: "token"))
                case .success(let t): token = t
                }
            }
            environment = host.claudeEnvironment(token: token)
            arguments = Ask.arguments(for: request)
        }
        guard permitted(request, runID) else { return nil }
        onRoute?(engine, cli, arguments)
        guard permitted(request, runID) else { return nil }
        let helper = Helper(cli, arguments, directory: cwd, environment: environment,
                            input: Data(request.prompt.utf8), diagnostics: true)
        let session = (reader: request.reader(for: engine), checked: false)
        do {
            let left = ContinuousClock.now.duration(to: stop) / .seconds(1)
            let result = try await helper.perform(left, permits: { request.permitsSend }, state: session) {
                [weak self] session, data -> CLIResult? in
                guard let line = String(data: data, encoding: .utf8) else { return nil }
                let (item, facts) = session.reader.read(line)
                switch item {
                case .final(let answer):
                    if !session.checked {
                        switch answer {
                        case .answered, .malformed:
                            return CLIResult(outcome: .failed("the CLI answered without describing its session; not believed"),
                                             facts: Ask.Facts(detail: "unchecked-session", usage: facts?.usage, turns: facts?.turns))
                        case .failed, .unavailable: break
                        }
                    }
                    return CLIResult(outcome: answer, facts: facts ?? Ask.Facts(detail: "refused-session"))
                case .session: session.checked = true
                case .ignore: return nil
                case .delta, .note: break
                }
                // One notification at a time. A slow transcript cannot queue
                // unlimited callbacks or outlive the session's terminal line.
                DispatchQueue.main.sync { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.permitted(request, runID) else { return }
                        switch item {
                        case .delta(let text): self.onTranscript?(text)
                        case .note(let text), .session(let text): self.onNote?(text)
                        case .final, .ignore: break
                        }
                    }
                }
                return nil
            }
            switch result {
            case .answered(let answer): return answer
            case .exited(let exit):
                let detail = switch exit.status {
                case .exited(0): "no-result"
                case .exited(let code): "exit-\(code)"
                case .signalled(let signal): "signal-\(signal)"
                }
                let why = exit.status == .exited(0) ? "exited without a result" : exit.status.description
                let err = String(decoding: exit.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                return CLIResult(outcome: .failed("\(engine.rawValue) \(why)" + (err.isEmpty ? "" : "\n" + err)),
                                 facts: Ask.Facts(detail: detail))
            }
        } catch {
            switch error {
            case .cancelled:
                if active?.id == runID { cancel() }
                return nil
            case .expired:
                return CLIResult(outcome: .failed("\(engine.rawValue) gave no answer within \(Int(deadline)) seconds"),
                                 facts: Ask.Facts(), timedOut: true)
            case .launch:
                return CLIResult(outcome: .unavailable("Could not start \(cli). \(error.localizedDescription)"),
                                 facts: Ask.Facts(detail: "launch"))
            case .io, .close, .tooLarge:
                return CLIResult(outcome: .failed(error.localizedDescription), facts: Ask.Facts(detail: "io"))
            }
        }
    }

    /// Where Codex reads `request`'s schema and system prompt: one pair of
    /// files per feature in a private directory, rewritten before each
    /// run. Fixed text, nothing of the screen. Nil when they cannot be
    /// written.
    static func writeContract(_ request: Ask.Request) -> Ask.ContractFiles? {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcmonad-ask-contract", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let schema = dir.appendingPathComponent("\(request.contract.kind.rawValue).schema.json")
            let instructions = dir.appendingPathComponent("\(request.contract.kind.rawValue).instructions.md")
            try Data(request.contract.schema.utf8).write(to: schema, options: .atomic)
            try Data(request.contract.systemPrompt.utf8).write(to: instructions, options: .atomic)
            return Ask.ContractFiles(schema: schema.path, instructions: instructions.path)
        } catch {
            return nil
        }
    }

    static let killGrace = Helper.killGrace

    package func cancel() {
        if let id = active?.id { finish(nil, runID: id, end: .cancelled) }
    }

    /// Retire the entire run before invoking a callback. It may immediately
    /// start another question, which an old timeout must never cancel.
    private func finish(_ outcome: Ask.Outcome?, runID: UUID, end: Ask.End? = nil) {
        guard var run = active, run.id == runID else { return }
        active = nil
        run.task.cancel()
        run.expiry.cancel()
        run.receipt.close(outcome, end: end, at: Date())
        let deliver = onFinished
        ledger.record(run.receipt, under: run.retention)
        if let outcome { deliver?(outcome) }
    }
}
