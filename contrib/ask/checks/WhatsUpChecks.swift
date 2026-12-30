@testable import MCAsk
@testable import MCWindowModel
import Foundation
import Testing

enum WhatsUpChecks {
    // MARK: WhatsUp

    @Test static func checkWhatsUp() {
        for text in ["what's up", "Whats up?", "WHAT IS UP!", "what’s up on my desks", "sup", "  sup?  "] {
            precondition(WhatsUp.matches(text), text)
        }
        for text in ["", "what", "whatsupdog", "supper", "where is up", "what's up?tell me", "timer 5 what's up"] {
            precondition(!WhatsUp.matches(text), text)
        }
        precondition(WhatsUp.systemPrompt.contains("caveman"))
        precondition(WhatsUp.claudeArguments.contains(WhatsUp.schemaJSON))
        let tags: Set<String> = ["3", "o5"]
        let ok = #"{"type":"result","is_error":false,"structured_output":{"workspaces":[{"tag":"3","summary":"Deploy work.","reason":"title 'deploy notes'"},{"tag":"3","summary":"dup","reason":"dup"},{"tag":"zz","summary":"invented","reason":"none"},{"tag":"o5","summary":"Cats.","reason":"title 'cat videos'"},{"tag":"o5"}]}}"#
        precondition(WhatsUp.parseLine(ok, knownTags: tags) == .final(.answered(.workspaces(
            summaries: [.init(tag: "3", summary: "Deploy work.", reason: "title 'deploy notes'"),
                        .init(tag: "o5", summary: "Cats.", reason: "title 'cat videos'")],
            droppedUnknownTags: 3))))
        let wrong = #"{"type":"result","is_error":false,"result":"x","structured_output":{"matches":[]}}"#
        precondition(WhatsUp.parseLine(wrong, knownTags: tags) == .final(.malformed("x")))
    }

    @Test @MainActor static func checkWhatsUpCache() {
        func w(_ id: UInt32, _ app: String, _ title: String) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: 1, appName: app, title: title, bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: false, isFloating: false)
        }
        func snap(_ screens: [(String, [OverlayWindowEntry])], _ hidden: [(String, [OverlayWindowEntry])]) -> OverlaySnapshot {
            OverlaySnapshot(debugOverlays: false,
                            screens: screens.enumerated().map { OverlayScreenEntry(screenId: $0.offset, frame: .zero, workspaceTag: $0.element.0, isActive: $0.offset == 0, windows: $0.element.1) },
                            hiddenWorkspaces: hidden.map { OverlayHiddenWorkspace(tag: $0.0, windows: $0.1) },
                            ignoredWindows: [])
        }
        var hashes: [UInt32: Int] = [7: 1]
        let suite = "mcmonad-checks-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = WhatsUpCache(text: { _ in nil }, textHash: { hashes[$0] }, quiet: { false },
                                 preferences: preferences, runner: RecordingRunner())
        cache.setEnabled(true)
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy")])], [("o5", [w(9, "Chrome", "cats")]), ("z", [])]))
        precondition(cache.order == ["3", "o5"])
        precondition(cache.due() == ["3", "o5"], "new workspaces are due")
        precondition(cache.rows == [.init(tag: "3", summary: nil, refreshing: false), .init(tag: "o5", summary: nil, refreshing: false)])
        // An answer lands for both, matching the fingerprints they were asked with.
        let asked = ["3": cache.entries["3"]!.fingerprint, "o5": cache.entries["o5"]!.fingerprint]
        let t0 = Date()
        cache.apply([.init(tag: "3", summary: "Deploy.", reason: "title"), .init(tag: "o5", summary: "Cats.", reason: "title")], asked: asked, at: t0)
        precondition(cache.due(at: t0).isEmpty, "fresh after apply")
        precondition(cache.rows[0].summary?.summary == "Deploy.")
        // Same windows, new OCR text: not due until the summary is old enough.
        hashes[7] = 2
        cache.noteTextChanged()
        precondition(cache.due(at: t0.addingTimeInterval(60)).isEmpty)
        precondition(cache.due(at: t0.addingTimeInterval(WhatsUpCache.textRefreshAge)) == ["3"])
        // A title change is text too.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [w(9, "Chrome", "cats")])]))
        precondition(cache.due(at: t0.addingTimeInterval(60)).isEmpty)
        // A new window on o5 changes its window set: due at once; 3 keeps its summary.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [w(9, "Chrome", "cats"), w(10, "Slack", "geo")])]))
        precondition(cache.due(at: t0.addingTimeInterval(60)) == ["o5"], "\(cache.due(at: t0.addingTimeInterval(60)))")
        precondition(cache.rows[1].summary?.summary == "Cats.", "old summary shown while stale")
        // A workspace that lost every window is gone from the rows.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [])]))
        precondition(cache.order == ["3"] && cache.entries["o5"] == nil)
        // A workspace the model left out is not asked again until it changes.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [w(9, "Chrome", "cats"), w(10, "Slack", "geo")])]))
        precondition(cache.due(at: t0) == ["o5"])
        cache.apply([], asked: ["o5": cache.entries["o5"]!.fingerprint], at: t0)
        precondition(cache.due(at: t0.addingTimeInterval(60)).isEmpty, "omitted tag is fresh")
        precondition(cache.rows[1].summary == nil && cache.rows[1].tag == "o5", "row stays, without a summary")
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [])]))
        // An answer for a fingerprint whose TEXT moved meanwhile keeps the summary and waits for the age gate…
        let fp3 = cache.entries["3"]!.fingerprint
        cache.apply([.init(tag: "3", summary: "Later.", reason: "r")], asked: ["3": WhatsUpCache.Fingerprint(structure: fp3.structure, text: 0)], at: t0)
        precondition(cache.rows[0].summary?.summary == "Later.")
        precondition(cache.due(at: t0).isEmpty, "text moved during the call: not due until the age gate")
        precondition(cache.due(at: t0.addingTimeInterval(WhatsUpCache.textRefreshAge)) == ["3"])
        // …whereas a moved window set is due at once.
        cache.apply([.init(tag: "3", summary: "Later2.", reason: "r")], asked: ["3": WhatsUpCache.Fingerprint(structure: 0, text: fp3.text)], at: t0)
        precondition(cache.due(at: t0) == ["3"], "window set moved during the call: due now")
    }

    @MainActor final class RecordingRunner: AskRunning {
        var onFinished: ((Ask.Outcome) -> Void)?
        var prompts: [String] = []
        var completions: [(Ask.Outcome) -> Void] = []
        var running = false

        func start(_ request: Ask.Request) {
            prompts.append(request.prompt)
            completions.append(onFinished!)
            running = true
        }
        func cancel() { running = false }
    }

    /// A controllable clock; even a cancelled sleep can resume, as can an
    /// already enqueued callback in production. The cache must reject it.
    @MainActor final class SuspendedClock {
        var sleepers: [CheckedContinuation<Void, Never>] = []
        func wait(_ seconds: TimeInterval) async throws {
            await withCheckedContinuation { sleepers.append($0) }
        }
        func resume() {
            let waiting = sleepers
            sleepers = []
            for continuation in waiting { continuation.resume() }
        }
    }

    @MainActor static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test @MainActor static func checkMonitoringPrivacy() async {
        let suite = "mcmonad-privacy-checks-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let runner = RecordingRunner()
        let clock = SuspendedClock()
        var quiet = true
        var reads = 0
        let cache = WhatsUpCache(text: { _ in reads += 1; return "private screen text" },
                                 textHash: { _ in 1 }, quiet: { quiet }, preferences: preferences,
                                 runner: runner, wait: clock.wait)
        let window = OverlayWindowEntry(windowId: 7, pid: 1, appName: "App", title: "private title",
                                         bundleId: nil, workspaceTag: nil, frame: .zero,
                                         isFocused: true, isFloating: false)
        let snap = OverlaySnapshot(debugOverlays: false, screens: [],
                                    hiddenWorkspaces: [.init(tag: "hidden", windows: [window])],
                                    ignoredWindows: [])
        precondition(!cache.isEnabled, "fresh installs must not send background screen data")
        cache.noteSnapshot(snap)
        cache.noteTextChanged()
        cache.refreshNow()
        cache.refreshNow(force: true)
        await settle()
        precondition(runner.prompts.isEmpty && reads == 0 && clock.sleepers.isEmpty,
                     "neither idle nor forced refresh may bypass the off switch")

        cache.setEnabled(true)
        await settle()
        precondition(!clock.sleepers.isEmpty)
        quiet = false
        clock.resume()
        await settle()
        precondition(runner.prompts.isEmpty, "returning to the keyboard revokes a queued idle call")

        quiet = true
        cache.noteTextChanged()
        await settle()
        precondition(!clock.sleepers.isEmpty)
        cache.setEnabled(false)
        quiet = false
        cache.setEnabled(true)
        clock.resume()
        await settle()
        precondition(runner.prompts.isEmpty, "off/on must not revive old queued work")

        cache.refreshNow(force: true)
        precondition(runner.prompts.count == 1 && runner.running && reads == 1)
        precondition(runner.prompts[0].contains("private title") && runner.prompts[0].contains("private screen text"),
                     "explicit opt-in exercises the real prompt builder")
        let oldCompletion = runner.completions[0]
        cache.setEnabled(false)
        precondition(!runner.running && !cache.isRefreshing && cache.rows.isEmpty)
        cache.noteSnapshot(snap)
        cache.noteTextChanged()
        cache.refreshNow(force: true)
        precondition(runner.prompts.count == 1)
        let answer = Ask.Outcome.answered(.workspaces(summaries: [.init(tag: "hidden", summary: "Private summary", reason: "evidence")], droppedUnknownTags: 0))
        oldCompletion(answer)
        precondition(cache.rows.isEmpty, "a late answer cannot restore cleared summaries")

        cache.setEnabled(true)
        cache.refreshNow(force: true)
        precondition(runner.prompts.count == 2 && cache.isRefreshing)
        oldCompletion(answer)
        precondition(cache.isRefreshing && cache.summariesAsOf == nil,
                     "an old answer cannot complete a newly authorised call")
        runner.completions[1](answer)
        precondition(cache.rows.first?.summary?.summary == "Private summary")

        quiet = true
        cache.noteSnapshot(OverlaySnapshot(debugOverlays: false,
            screens: [.init(screenId: 0, frame: .zero, workspaceTag: "new", isActive: true, windows: [window])],
            hiddenWorkspaces: [], ignoredWindows: []))
        cache.refreshNow() // queues the minimum-gap retry
        await settle()
        precondition(!clock.sleepers.isEmpty)
        cache.setEnabled(false)
        clock.resume()
        await settle()
        precondition(runner.prompts.count == 2 && cache.rows.isEmpty, "off cancels rate-limited retries too")

        let restarted = WhatsUpCache(text: { _ in nil }, textHash: { _ in nil }, quiet: { true },
                                     preferences: preferences, runner: RecordingRunner())
        precondition(!restarted.isEnabled, "the off choice survives restart")
        cache.setEnabled(true)
        let optedIn = WhatsUpCache(text: { _ in nil }, textHash: { _ in nil }, quiet: { false },
                                   preferences: preferences, runner: RecordingRunner())
        precondition(optedIn.isEnabled, "only an explicit opt-in survives restart")
        cache.setEnabled(false)
        await settle()
        clock.resume()
        await settle()
    }
}
