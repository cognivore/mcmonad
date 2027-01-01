@testable import MCAsk
@testable import MCWindowModel
import Foundation
import Testing
import os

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
        let workspaces = ["3", "o5"].map { Ask.ManifoldWorkspace(tag: $0, onScreen: true, windows: []) }
        let m = Ask.Manifold(question: "sup", currentWorkspace: nil, workspaces: workspaces)
        let request = WhatsUp.request(for: m, during: MonitoringBurst(now: { .now }))
        let arguments = Ask.arguments(for: request)
        precondition(request.contract.kind == .whatsUp && arguments.contains(WhatsUp.schemaJSON))
        precondition(arguments.contains(WhatsUp.systemPrompt) && !arguments.contains(request.prompt))
        func parse(_ line: String) -> Ask.StreamItem {
            var reader = request.reader(for: .claude)
            return reader.read(line).item
        }
        let ok = #"{"type":"result","is_error":false,"structured_output":{"workspaces":[{"tag":"3","summary":"Deploy work.","reason":"title 'deploy notes'"},{"tag":"3","summary":"dup","reason":"dup"},{"tag":"zz","summary":"invented","reason":"none"},{"tag":"o5","summary":"Cats.","reason":"title 'cat videos'"},{"tag":"o5"},{"tag":3,"summary":"num","reason":"r"}]}}"#
        precondition(parse(ok) == .final(.answered(.workspaces(
            summaries: [.init(tag: "3", summary: "Deploy work.", reason: "title 'deploy notes'"),
                        .init(tag: "o5", summary: "Cats.", reason: "title 'cat videos'")],
            droppedUnknownTags: 4))))
        let empty = #"{"type":"result","is_error":false,"structured_output":{"workspaces":[]}}"#
        precondition(parse(empty) == .final(.answered(.workspaces(summaries: [], droppedUnknownTags: 0))))
        let wrong = #"{"type":"result","is_error":false,"result":"x","structured_output":{"matches":[]}}"#
        precondition(parse(wrong) == .final(.malformed("x")))
        let nonObject = #"{"type":"result","is_error":false,"result":"x","structured_output":{"workspaces":["3"]}}"#
        precondition(parse(nonObject) == .final(.malformed("x")))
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
        precondition(cache.report?.rows == [.init(tag: "3", summary: nil, refreshing: false), .init(tag: "o5", summary: nil, refreshing: false)])
        // An answer lands for both, matching the fingerprints they were asked with.
        let asked = ["3": cache.entries["3"]!.fingerprint, "o5": cache.entries["o5"]!.fingerprint]
        let t0 = Date()
        cache.apply([.init(tag: "3", summary: "Deploy.", reason: "title"), .init(tag: "o5", summary: "Cats.", reason: "title")], asked: asked, at: t0)
        precondition(cache.due(at: t0).isEmpty, "fresh after apply")
        precondition(cache.report?.rows[0].summary?.summary == "Deploy.")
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
        precondition(cache.report?.rows[1].summary?.summary == "Cats.", "old summary shown while stale")
        // A workspace that lost every window is gone from the rows.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [])]))
        precondition(cache.order == ["3"] && cache.entries["o5"] == nil)
        // A workspace the model left out is not asked again until it changes.
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [w(9, "Chrome", "cats"), w(10, "Slack", "geo")])]))
        precondition(cache.due(at: t0) == ["o5"])
        cache.apply([], asked: ["o5": cache.entries["o5"]!.fingerprint], at: t0)
        precondition(cache.due(at: t0.addingTimeInterval(60)).isEmpty, "omitted tag is fresh")
        precondition(cache.report?.rows[1].summary == nil && cache.report?.rows[1].tag == "o5", "row stays, without a summary")
        cache.noteSnapshot(snap([("3", [w(7, "Ghostty", "deploy done")])], [("o5", [])]))
        // An answer for a fingerprint whose TEXT moved meanwhile keeps the summary and waits for the age gate…
        let fp3 = cache.entries["3"]!.fingerprint
        cache.apply([.init(tag: "3", summary: "Later.", reason: "r")], asked: ["3": WhatsUpCache.Fingerprint(structure: fp3.structure, text: 0)], at: t0)
        precondition(cache.report?.rows[0].summary?.summary == "Later.")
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

    @Test @MainActor static func checkBursts() async {
        let suite = "mcmonad-burst-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let oldSwitch = "whatsUpMonitoringEnabledOpenAI"
        preferences.set(true, forKey: oldSwitch)
        let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        func advance(_ seconds: Int) { time.withLock { $0 = $0.advanced(by: .seconds(seconds)) } }
        let wake = SuspendedClock()
        let runner = RecordingRunner()
        let window = OverlayWindowEntry(windowId: 7, pid: 1, appName: "App", title: "Test", bundleId: nil,
                                         workspaceTag: nil, frame: .zero, isFocused: true, isFloating: false)
        let snap = OverlaySnapshot(debugOverlays: false, screens: [],
                                   hiddenWorkspaces: [.init(tag: "test", windows: [window])], ignoredWindows: [])
        let cache = WhatsUpCache(text: { _ in nil }, textHash: { _ in 1 }, quiet: { false },
                                 preferences: preferences, runner: runner,
                                 now: { time.withLock { $0 } }, sleepUntil: { _ in try await wake.wait(0) })
        cache.noteSnapshot(snap)
        precondition(cache.requestIndex() == nil && preferences.object(forKey: oldSwitch) == nil,
                     "neither an old persistent opt-in nor a request may start a burst")
        cache.setEnabled(true)
        precondition(cache.remainingMinutes == 60)
        await settle()
        advance(59 * 60 + 59)
        cache.noteSnapshot(snap)
        cache.noteTextChanged()
        cache.refreshNow()
        _ = cache.report?.rows
        precondition(cache.remainingMinutes == 1, "idle reads and display updates never add time")
        guard let first = cache.requestIndex() else { preconditionFailure("first request refused early") }
        precondition(cache.remainingMinutes == 16)
        precondition(cache.requestIndex() === first && cache.remainingMinutes == 31)
        advance(1)
        wake.resume()
        await settle()
        precondition(cache.remainingMinutes == 30 && !wake.sleepers.isEmpty,
                     "the original alarm must respect both extensions")
        cache.refresh(after: first)
        precondition(runner.running && cache.remainingMinutes == 30, "completion of a forced read is not a second request")
        let late = runner.completions[0]
        advance(30 * 60)
        wake.resume()
        await settle()
        precondition(!runner.running, "expiry must cancel work without waiting for another UI event")
        precondition(!cache.isEnabled && !cache.isRefreshing && cache.report == nil && cache.requestIndex() == nil)
        cache.setEnabled(true)
        precondition(!first.permitsSend && cache.remainingMinutes == 60, "a queued read belongs to its original burst")
        cache.refresh(after: first)
        #expect(!cache.isRefreshing && runner.prompts.count == 1)
        guard let second = cache.requestIndex() else { preconditionFailure("a fresh opt-in must allow requests") }
        cache.refresh(after: second)
        let answer = Ask.Outcome.answered(.workspaces(summaries: [.init(tag: "test", summary: "S", reason: "R")],
                                                       droppedUnknownTags: 0))
        late(answer)
        precondition(cache.isRefreshing && cache.report?.summariesAsOf == nil)
        runner.completions[1](answer)
        precondition(cache.report?.summariesAsOf != nil)
        advance(75 * 60)
        // Simulate wake from sleep before the expiry task has had a turn on the main actor.
        cache.refresh(after: second)
        precondition(cache.remainingMinutes == nil && cache.report == nil && cache.entries.isEmpty)
        precondition(cache.requestIndex() == nil && runner.prompts.count == 2, "expiry at the exact deadline wins")
        cache.setEnabled(true)
        let retiring = cache.requestIndex()
        cache.setEnabled(false)
        cache.setEnabled(true)
        wake.resume()
        await settle()
        precondition(retiring?.permitsSend == false && cache.remainingMinutes == 60,
                     "a cancelled alarm must not end the next burst")
        cache.setEnabled(false)
        wake.resume()
        await settle()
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
        cache.refresh(after: MonitoringBurst(now: { .now }))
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

        guard let first = cache.requestIndex() else { preconditionFailure("explicit opt-in refused") }
        cache.refresh(after: first)
        precondition(runner.prompts.count == 1 && runner.running && reads == 1)
        precondition(runner.prompts[0].contains("private title") && runner.prompts[0].contains("private screen text"),
                     "explicit opt-in exercises the real prompt builder")
        let oldCompletion = runner.completions[0]
        cache.setEnabled(false)
        precondition(!runner.running && !cache.isRefreshing && cache.report == nil)
        cache.noteSnapshot(snap)
        cache.noteTextChanged()
        cache.refresh(after: first)
        precondition(runner.prompts.count == 1)
        let answer = Ask.Outcome.answered(.workspaces(summaries: [.init(tag: "hidden", summary: "Private summary", reason: "evidence")], droppedUnknownTags: 0))
        oldCompletion(answer)
        precondition(cache.report == nil, "a late answer cannot restore cleared summaries")

        cache.setEnabled(true)
        guard let second = cache.requestIndex() else { preconditionFailure("second opt-in refused") }
        cache.refresh(after: second)
        precondition(runner.prompts.count == 2 && cache.isRefreshing)
        oldCompletion(answer)
        precondition(cache.isRefreshing && cache.report?.summariesAsOf == nil,
                     "an old answer cannot complete a newly authorised call")
        runner.completions[1](answer)
        precondition(cache.report?.rows.first?.summary?.summary == "Private summary")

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
        precondition(runner.prompts.count == 2 && cache.report == nil, "off cancels rate-limited retries too")

        let restarted = WhatsUpCache(text: { _ in nil }, textHash: { _ in nil }, quiet: { true },
                                     preferences: preferences, runner: RecordingRunner())
        precondition(!restarted.isEnabled, "the off choice survives restart")
        cache.setEnabled(true)
        let optedIn = WhatsUpCache(text: { _ in nil }, textHash: { _ in nil }, quiet: { false },
                                   preferences: preferences, runner: RecordingRunner())
        precondition(!optedIn.isEnabled, "even an explicit opt-in ends at restart")
        cache.setEnabled(false)
        await settle()
        clock.resume()
        await settle()
    }
}
