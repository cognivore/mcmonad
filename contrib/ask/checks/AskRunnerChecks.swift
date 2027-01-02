@testable import MCAsk
import Foundation
import Testing
import os

enum AskRunnerChecks {
    /// The real runner against a fake `codex` and a fake `claude`: shell
    /// scripts that print their CLI's stream. No network, no real CLI.
    @Test @MainActor static func checkAskRunner() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcmonad-ask-checks-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func fake(_ name: String, _ body: String) throws -> String {
            let path = dir.appendingPathComponent(name).path
            try ("#!/bin/sh\ncat > /dev/null\n" + body).write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        // Observe the actual event. A busy main actor can take longer
        // than a guessed launch delay to schedule the first turn.
        func wait(_ seconds: TimeInterval = 3, until fulfilled: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !fulfilled() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
        let initLine = #"{"type":"system","subtype":"init","model":"m","tools":["StructuredOutput"],"mcp_servers":[],"permissionMode":"dontAsk"}"#
        let result = #"{"type":"result","subtype":"success","is_error":false,"num_turns":2,"usage":{"input_tokens":1300,"output_tokens":200,"cache_read_input_tokens":5},"structured_output":{"matches":[{"id":7,"reason":"SECRET-REASON"}]}}"#
        let good = try fake("good", "echo '\(initLine)'\necho '\(result)'\n")
        let silent = try fake("silent", "echo '\(result)'\n")
        let broken = try fake("broken", "echo SECRET-STDERR >&2\nexit 3\n")
        let claudeRan = dir.appendingPathComponent("claude-ran").path
        let claudeWitness = try fake("claude-witness", "touch '\(claudeRan)'\necho '\(initLine)'\necho '\(result)'\n")
        // Codex: its schema file must hold the contract; it saves its
        // arguments, which must not hold the prompt.
        let codexArgs = dir.appendingPathComponent("codex-args").path
        let codexLines = [#"{"type":"thread.started","thread_id":"t"}"#,
                          #"{"type":"item.completed","item":{"id":"e","type":"error","message":"Code Mode is unavailable"}}"#,
                          #"{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"{\"matches\":[{\"id\":7,\"reason\":\"SECRET-REASON\"}]}"}}"#,
                          #"{"type":"turn.completed","usage":{"input_tokens":1300,"cached_input_tokens":300,"output_tokens":200}}"#]
        let codexGood = try fake("codex-good", """
            printf '%s\\n' "$@" > '\(codexArgs)'
            prev=""; for a in "$@"; do if [ "$prev" = "--output-schema" ]; then grep -q matches "$a" || exit 9; fi; prev="$a"; done
            \(codexLines.map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n"))

            """)
        let codexBroken = try fake("codex-broken", "echo SECRET-CODEX-STDERR >&2\nexit 1\n")
        let codexTool = try fake("codex-tool", """
            printf '%s\\n' '{"type":"thread.started","thread_id":"t"}'
            printf '%s\\n' '{"type":"item.started","item":{"id":"c","type":"command_execution","command":"cat ~/x"}}'
            sleep 30

            """)
        // Screen text in the prompt, the model's words in the answer, an
        // error's words on stderr: none of them may reach a log line.
        let request = Ask.Request(scope: .whereIs([7]), prompt: "SECRET-SCREEN-TEXT")
        let answered = Ask.Outcome.answered(.windows(matches: [.init(windowId: 7, reason: "SECRET-REASON")], droppedUnknownIds: 0))
        let token = String(repeating: "k", count: 40)
        var logged: [String] = []
        let ledger = AskLedger(write: { logged.append($0) })
        func run(_ settings: ClaudeAccess.Settings) async -> Ask.Outcome {
            let runner = AskRunner(ledger: ledger, loadSettings: { .success(settings) })
            return await withCheckedContinuation { done in
                runner.onFinished = { done.resume(returning: $0) }
                runner.start(request)
            }
        }
        func engines() -> [Ask.Engine] { ledger.recent()[0].runs.map(\.engine) }
        // Codex answers: Claude is never started.
        let first = await run(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: codexGood))
        try #require(first == answered)
        try #require(!exists(claudeRan), "Claude was asked after Codex answered")
        let receipt = ledger.recent()[0]
        try #require(receipt.kind == .whereIs && receipt.end == .answered && receipt.named == 1 && receipt.dropped == 0)
        try #require(receipt.runs.count == 1 && receipt.runs[0].engine == .codex && receipt.runs[0].end == .answered)
        try #require(receipt.runs[0].facts == Ask.Facts(detail: "completed", usage: Ask.Usage(input: 1000, output: 200, cacheRead: 300, cacheWrite: 0)))
        try #require(logged.count == 1 && logged[0].hasPrefix("ASK: id=\(receipt.id) kind=where-is end=answered ")
                     && logged[0].contains(" run=codex:gpt-6-astra:medium:answered/completed,")
                     && logged[0].hasSuffix(",tokens=1000+200,cache=300+0"))
        let sentArgs = (try? String(contentsOfFile: codexArgs, encoding: .utf8)) ?? ""
        try #require(sentArgs.contains("--ephemeral") && !sentArgs.contains("SECRET"), "the prompt reached Codex's arguments")
        // Codex fails: Claude answers, and the receipt keeps both runs.
        let fellBack = await run(ClaudeAccess.Settings(cli: good, codexCLI: codexBroken))
        try #require(fellBack == answered)
        try #require(engines() == [.codex, .claude] && ledger.recent()[0].runs[0].end == .failed
                     && ledger.recent()[0].runs[0].facts.detail == "exit-1" && ledger.recent()[0].runs[1].end == .answered)
        try #require(logged.last!.contains(" run=codex:gpt-6-astra:medium:failed/exit-1,")
                     && logged.last!.contains(" run=claude:claude-fable-5-1:low:answered/success,")
                     && logged.last!.hasSuffix(",turns=2,tokens=1300+200,cache=5+0"))
        // No Codex at all, or a Codex that reaches for a tool: Claude answers.
        let noCodex = await run(ClaudeAccess.Settings(cli: good, codexCLI: dir.appendingPathComponent("none").path))
        try #require(noCodex == answered)
        try #require(ledger.recent()[0].runs[0].facts.detail == "not-executable" && ledger.recent()[0].runs[0].end == .unavailable)
        let refusing = Date()
        let refused = await run(ClaudeAccess.Settings(cli: good, codexCLI: codexTool))
        try #require(refused == answered)
        try #require(Date().timeIntervalSince(refusing) < 10, "a Codex that used a tool was left running")
        try #require(ledger.recent()[0].runs[0].facts.detail == "refused-session" && ledger.recent()[0].runs[0].end == .failed)
        // Neither answers: every reason on screen, only how in the receipt.
        guard case .failed(let why) = await run(ClaudeAccess.Settings(cli: broken, codexCLI: codexBroken)),
              why.contains("codex: codex exited with status 1"), why.contains("SECRET-CODEX-STDERR"),
              why.contains("claude: claude exited with status 3"), why.contains("SECRET-STDERR") else {
            Issue.record("two failed CLIs")
            return
        }
        try #require(ledger.recent()[0].runs.map(\.facts.detail) == ["exit-1", "exit-3"] && ledger.recent()[0].end == .failed)
        guard case .failed(let unbelieved) = await run(ClaudeAccess.Settings(cli: silent, codexCLI: codexBroken)),
              unbelieved.contains("not believed") else {
            Issue.record("an answer from a session that never described itself was believed")
            return
        }
        // An answer in the wrong shape.
        let prose = try fake("prose", "echo '\(initLine)'\necho '{\"type\":\"result\",\"is_error\":false,\"result\":\"prose\"}'\n")
        guard case .malformed = await run(ClaudeAccess.Settings(cli: prose, codexCLI: codexBroken)) else {
            Issue.record("malformed")
            return
        }
        // A cancelled run reports nothing.
        let slow = try fake("slow", "sleep 30\n")
        // A timeout delivers once, after retiring its run. A new question
        // started by that callback cannot be cancelled by the old worker.
        let deadlines = AskLedger(write: { _ in })
        var outcomes: [Ask.Outcome] = []
        let timed = AskRunner(ledger: deadlines, windowDeadline: 0.25, loadSettings: {
            let path = outcomes.isEmpty ? slow : "/nonexistent/mcmonad-cli"
            return .success(ClaudeAccess.Settings(cli: path, codexCLI: path))
        })
        timed.onFinished = { [weak timed] outcome in
            outcomes.append(outcome)
            if outcomes.count == 1 { timed?.start(request) }
        }
        timed.start(request)
        try await wait { outcomes.count == 2 }
        #expect(outcomes.count == 2)
        #expect(deadlines.recent().map(\.end) == [.unavailable, .timedOut])
        let runner = AskRunner(ledger: ledger, loadSettings: { .success(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: slow)) })
        var reported = 0
        defer { runner.cancel() }
        var startedRoute = false
        runner.onRoute = { _, _, _ in startedRoute = true }
        runner.onFinished = { _ in reported += 1 }
        runner.start(request)
        try await wait { startedRoute }
        runner.cancel()
        try #require(startedRoute, "The cancellable provider never started.")
        try #require(reported == 0, "a cancelled run reported an outcome")
        try #require(ledger.recent()[0].end == .cancelled && !exists(claudeRan), "a cancelled run left no receipt, or fell back")
        // A transcript callback may close the question before fallback.
        let interrupted = AskRunner(ledger: deadlines, loadSettings: {
            .success(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: codexBroken))
        })
        interrupted.onTranscript = { [weak interrupted] _ in interrupted?.cancel() }
        interrupted.onFinished = { _ in reported += 1 }
        interrupted.start(request)
        try await wait { deadlines.recent().first?.end == .cancelled }
        #expect(deadlines.recent().map(\.end) == [.cancelled, .unavailable, .timedOut])
        #expect(reported == 0 && !exists(claudeRan))
        // A CLI that ignores SIGTERM is killed: it holds the prompt.
        let pidFile = dir.appendingPathComponent("stubborn.pid").path
        let stubborn = try fake("stubborn", "trap '' TERM\necho $$ > '\(pidFile)'\nwhile :; do sleep 1; done\n")
        let holder = AskRunner(ledger: ledger, loadSettings: { .success(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: stubborn)) })
        holder.onFinished = { _ in reported += 1 }
        func startedPID() -> pid_t? {
            guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8), text.last == "\n",
                  let pid = pid_t(text.dropLast()), pid > 1 else { return nil }
            return pid
        }
        holder.start(request)
        defer { holder.cancel() }
        var launched: pid_t?
        try await wait {
            launched = startedPID()
            return launched != nil
        }
        let pid = try #require(launched, "The CLI did not signal that it was ignoring SIGTERM.")
        holder.cancel()
        func gone() -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
        try await wait(AskRunner.killGrace + 1, until: gone)
        #expect(gone(), "A CLI that ignored SIGTERM outlived its question.")
        #expect(reported == 0 && !exists(claudeRan))
        // Cancelled in the same turn it started: no CLI is launched at all.
        let marker = dir.appendingPathComponent("launched").path
        let witness = try fake("witness", "touch '\(marker)'\n")
        let eager = AskRunner(ledger: ledger, loadSettings: { .success(ClaudeAccess.Settings(cli: witness, codexCLI: witness)) })
        eager.onFinished = { _ in reported += 1 }
        eager.start(request)
        eager.cancel()
        try? await Task.sleep(for: .milliseconds(500))
        try #require(reported == 0 && !exists(marker), "a run cancelled before it began still ran")
        // The real launcher must refuse an expired recap even when its expiry task is delayed.
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        func recap() -> Ask.Request {
            let burst = MonitoringBurst(now: { now.withLock { $0 } })
            return Ask.Request(scope: .whatsUp([], burst), prompt: "synthetic")
        }
        let expiring = recap()
        let recorded = ledger.recent().first?.id
        eager.onRoute = { _,_,_ in now.withLock { $0 = $0.advanced(by: .seconds(3600)) } }
        eager.start(expiring)
        await WhatsUpChecks.settle()
        try #require(ledger.recent().first?.id != recorded && ledger.recent().first?.end == .cancelled)
        try #require(ledger.recent().first?.kind == .whatsUp)
        try #require(!expiring.permitsSend && !exists(marker) && !exists(claudeRan) && reported == 0,
                     "expiry immediately before launch must prevent both routes")
        var settingsLoaded = false
        let queued = AskRunner(ledger: ledger, loadSettings: {
            settingsLoaded = true
            return .success(ClaudeAccess.Settings(cli: witness, codexCLI: witness))
        })
        queued.start(expiring)
        await WhatsUpChecks.settle()
        try #require(!settingsLoaded && !exists(marker), "an expired request must not start provider setup")
        let fallback = AskRunner(ledger: ledger, loadSettings: {
            .success(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: codexBroken))
        })
        let retry = recap()
        var routes: [Ask.Engine] = []
        fallback.onRoute = { engine,_,_ in routes.append(engine) }
        fallback.onTranscript = { text in
            if text.contains("✗") { now.withLock { $0 = $0.advanced(by: .seconds(3601)) } }
        }
        fallback.start(retry)
        try await wait(15) { !retry.permitsSend }
        await WhatsUpChecks.settle()
        try #require(!retry.permitsSend && routes == [.codex] && !exists(claudeRan),
                     "an expired Codex request must not fall through to Claude")
        // A token command that fails: Claude is not started, and the receipt says why.
        guard case .failed(let reasons) = await run(ClaudeAccess.Settings(cli: claudeWitness, codexCLI: codexBroken,
                                                                         oauthToken: .command(["/usr/bin/false"]))),
              reasons.contains("OAuth token:") else {
            Issue.record("token command")
            return
        }
        try #require(ledger.recent()[0].runs.last?.facts.detail == "token" && !exists(claudeRan))
        // What reached the screen stays off the log, and off the disk: the
        // contract files hold the schema and system prompt only.
        try #require(!logged.isEmpty && !logged.contains { $0.contains("SECRET") })
        let contract = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcmonad-ask-contract")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: contract.path)) ?? [] {
            let body = (try? String(contentsOf: contract.appendingPathComponent(name), encoding: .utf8)) ?? ""
            try #require(!body.contains("SECRET"), "screen text reached \(name)")
        }
        // Kept in memory only: still in the ledger, no longer in the log.
        let quiet = logged.count
        var memoryOnly = ClaudeAccess.Settings(cli: good, codexCLI: codexGood)
        memoryOnly.retention.receipts = .memory
        _ = await run(memoryOnly)
        try #require(logged.count == quiet && ledger.recent()[0].end == .answered && ledger.retention.receipts == .memory)
        // A key command that exits but leaves a child holding its output
        // open does not hang the question: the deadline answers.
        let started = Date()
        guard case .failure = await ClaudeRoutes.fetch(.command(["/bin/sh", "-c", "sleep 5 & echo \(token)"]), deadline: 1) else {
            Issue.record("a held-open pipe was believed")
            return
        }
        try #require(Date().timeIntervalSince(started) < 3, "the deadline did not answer")
        guard case .success(token) = await ClaudeRoutes.fetch(.command(["/bin/echo", token])),
              case .failure = await ClaudeRoutes.fetch(.command([])),
              case .failure = await ClaudeRoutes.fetch(.command(["/bin/echo", token]), permits: { false }),
              case .failure = await ClaudeRoutes.fetch(.command(["/nonexistent/key-command"])) else {
            Issue.record("key commands")
            return
        }
        // Codex has the first 70 s, Claude what is left of 115.
        try #require(AskRunner.cliDeadline(.codex, elapsed: 0) == 70 && AskRunner.cliDeadline(.claude, elapsed: 72) == 43)
        try #require(AskRunner.cliDeadline(.codex, elapsed: 100) == 15 && AskRunner.cliDeadline(.claude, elapsed: 200) == 1)
    }

    /// Receipts, the ledger and its retention, and the settings that name it.
    @Test @MainActor static func checkAskReceipts() {
        // Only the result line has facts; a detail that could carry words carries nothing.
        var reader = Ask.Request(scope: .whereIs([]), prompt: "")
            .reader(for: .claude)
        precondition(reader.read(#"{"type":"assistant"}"#).facts == nil && reader.read("x").facts == nil)
        let facts = reader.read(#"{"type":"result","subtype":"error_max_turns","num_turns":4,"usage":{"input_tokens":9,"output_tokens":1}}"#).facts
        precondition(facts == Ask.Facts(detail: "error_max_turns", usage: Ask.Usage(input: 9, output: 1, cacheRead: 0, cacheWrite: 0), turns: 4), "\(String(describing: facts))")
        precondition(Ask.Facts(detail: "Not logged in").detail == nil && Ask.Facts(detail: "http-529").detail == "http-529")
        precondition(Ask.Facts(detail: String(repeating: "a", count: 41)).detail == nil)
        for message in [#"{"type":"result","usage":{"input_tokens":1}}"#, #"{"type":"result"}"#] {
            #expect(reader.read(message).facts == Ask.Facts())
        }
        // A receipt closes with counts, and renders without words.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var r = Ask.Receipt(id: "abcd1234", kind: .whatsUp, started: t0)
        r.runs = [Ask.CLIRun(engine: .codex, seconds: 0.4, end: .failed, facts: Ask.Facts(detail: "exit-1")),
                  Ask.CLIRun(engine: .claude, seconds: 3.25, end: .answered,
                             facts: Ask.Facts(detail: "success", usage: Ask.Usage(input: 1500, output: 100, cacheRead: 0, cacheWrite: 0), turns: 2))]
        r.close(.answered(.workspaces(summaries: [.init(tag: "3", summary: "SECRET", reason: "r")], droppedUnknownTags: 2)), at: t0.addingTimeInterval(3.5))
        precondition(r.end == .answered && r.named == 1 && r.dropped == 2 && r.tokens == 1600 && r.seconds == 3.5)
        precondition(r.logLine == "ASK: id=abcd1234 kind=whats-up end=answered seconds=3.5 named=1 dropped=2"
                     + " run=codex:gpt-6-astra:medium:failed/exit-1,0.4s"
                     + " run=claude:claude-fable-5-1:low:answered/success,3.2s,turns=2,tokens=1500+100,cache=0+0", r.logLine)
        precondition(r.menuLine(clock: { _ in "21:40" }) == "21:40  whats-up  answered in 3.5 s · 1.6k tokens · 1 named · codex → claude",
                     r.menuLine(clock: { _ in "21:40" }))
        var timedOut = Ask.Receipt(id: "x", kind: .whereIs, started: t0)
        timedOut.close(.failed("no answer"), end: .timedOut, at: t0)
        precondition(timedOut.end == .timedOut && timedOut.named == nil)
        // The ledger keeps receipts for the policy's hours, at most `cap`, newest first.
        var lines: [String] = []
        let ledger = AskLedger(write: { lines.append($0) })
        func receipt(_ id: String, _ at: Date) -> Ask.Receipt { Ask.Receipt(id: id, kind: .whereIs, started: at) }
        ledger.record(receipt("old", t0), under: nil, at: t0)
        ledger.record(receipt("new", t0.addingTimeInterval(3600)), under: Ask.Retention(receipts: .log, hours: 1), at: t0.addingTimeInterval(3600))
        precondition(ledger.recent(at: t0.addingTimeInterval(3600)).map(\.id) == ["new", "old"])
        precondition(ledger.recent(at: t0.addingTimeInterval(3601)).map(\.id) == ["new"], "an hour's policy keeps an hour")
        precondition(lines.count == 2)
        ledger.record(receipt("hushed", t0.addingTimeInterval(3700)), under: Ask.Retention(receipts: .memory, hours: 1), at: t0.addingTimeInterval(3700))
        precondition(lines.count == 2 && ledger.recent(at: t0.addingTimeInterval(3700)).first?.id == "hushed")
        // Unreadable settings keep the last policy.
        ledger.record(receipt("kept", t0.addingTimeInterval(3800)), under: nil, at: t0.addingTimeInterval(3800))
        precondition(lines.count == 2 && ledger.retention.receipts == .memory)
        for i in 0..<(AskLedger.cap + 10) { ledger.record(receipt("r\(i)", t0.addingTimeInterval(3900)), under: nil, at: t0.addingTimeInterval(3900)) }
        precondition(ledger.recent(at: t0.addingTimeInterval(3900)).count == AskLedger.cap)
        // claude.json's retention section: strict, like the rest of the file.
        func parse(_ json: String) -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem> { ClaudeAccess.parse(Data(json.utf8)) }
        guard case .success(let none) = parse("{}"), none.retention == Ask.Retention(receipts: .log, hours: 24),
              case .success(let mem) = parse(#"{"retention":{"receipts":"memory","hours":6}}"#),
              mem.retention == Ask.Retention(receipts: .memory, hours: 6),
              case .success(let half) = parse(#"{"retention":{"hours":168}}"#), half.retention.receipts == .log else {
            preconditionFailure("retention settings")
        }
        for bad in [#"{"retention":{"receipts":"disk"}}"#, #"{"retention":{"hours":0}}"#, #"{"retention":{"hours":169}}"#,
                    #"{"retention":{"hours":2.5}}"#, #"{"retention":{"hours":true}}"#, #"{"retention":{"keep":"all"}}"#,
                    #"{"retention":"memory"}"#] {
            guard case .failure = parse(bad) else { preconditionFailure("accepted \(bad)") }
        }
    }
}
