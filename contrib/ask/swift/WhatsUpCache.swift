import MCWindowModel
import Foundation
import os

/// One confirmed interval. The stdin writer checks the same expiry as the launcher,
/// including time spent asleep. No lock is held during I/O.
package final class MonitoringBurst: Sendable, Equatable {
    package static func == (lhs: MonitoringBurst, rhs: MonitoringBurst) -> Bool { lhs === rhs }

    typealias Instant = ContinuousClock.Instant
    private let now: @Sendable () -> Instant
    private let end: OSAllocatedUnfairLock<Instant?>

    init(now: @escaping @Sendable () -> Instant) {
        self.now = now
        end = OSAllocatedUnfairLock(initialState: now().advanced(by: .seconds(3600)))
    }

    private func live(extending: Bool = false) -> (deadline: Instant, left: Duration)? {
        end.withLock { deadline in
            let time = now()
            guard let current = deadline, time < current else { return nil }
            let next = extending ? current.advanced(by: .seconds(900)) : current
            if extending { deadline = next }
            return (next, time.duration(to: next))
        }
    }

    var permitsSend: Bool { live() != nil }
    fileprivate var deadline: Instant? { live()?.deadline }
    fileprivate var remainingMinutes: Int? { live().map { Int(($0.left / .seconds(60)).rounded(.up)) } }
    fileprivate func extend() -> Bool { live(extending: true) != nil }
    fileprivate func revoke() { end.withLock { $0 = nil } }
}

/// "What's up" answers, cached per workspace and kept current by what the
/// window manager reports — told, never asked. Every snapshot the brain
/// pushes and every screen-index re-read is folded into a per-workspace
/// fingerprint; only workspaces whose fingerprint moved are ever sent back
/// to the model, batched into one call:
///
///   * a change to a workspace's *window set* (windows added, removed,
///     moved) refreshes in the background after a short quiet period;
///   * a change to titles or recognised text refreshes in the background
///     too, but only once the workspace's summary is `textRefreshAge` old —
///     a terminal repainting all day costs a call every ten minutes at most;
///   * never more than one call per `minGap`, always batched;
///   * nothing in the background while the user is at the keyboard — the
///     recap is for when they step away; "! what's up" forces one.
///
/// Monitoring is off until the user explicitly enables it in the menu bar.
/// Every call (including a forced refresh) checks that choice at dispatch.
/// Asking for the cached index adds 15 minutes. A redraw or idle pass never extends it.
/// A workspace that did not change is never asked about again.
@MainActor
package final class WhatsUpCache {
    struct Fingerprint: Equatable {
        /// Window ids and their apps.
        let structure: Int
        /// Titles and recognised text.
        let text: Int
    }

    enum Staleness: Equatable {
        case fresh
        case textChanged
        case structureChanged
    }

    struct Entry: Equatable {
        var summary: WhatsUp.Summary?
        var summarisedAt: Date?
        var fingerprint: Fingerprint
        var staleness: Staleness
    }

    package struct Row: Equatable {
        package let tag: String
        package let summary: WhatsUp.Summary?
        /// A call for this workspace is in flight.
        package let refreshing: Bool
    }

    static let quietPeriod: TimeInterval = 3
    static let minGap: TimeInterval = 20
    static let textRefreshAge: TimeInterval = 600
    /// A summary needs far less of each window's text than a search does.
    static let textBudget = 40_000
    static let textPerWindow = 500
    private var burst: MonitoringBurst?
    private var expiry: Task<Void, Never>?
    private let now: @Sendable () -> MonitoringBurst.Instant
    private let sleepUntil: @MainActor (MonitoringBurst.Instant) async throws -> Void

    /// A due timer can be waiting its turn on the main actor after wake.
    package var remainingMinutes: Int? {
        guard let burst else { return nil }
        guard let minutes = burst.remainingMinutes else { stop(); return nil }
        return minutes
    }
    package var isEnabled: Bool { remainingMinutes != nil }
    private(set) var entries: [String: Entry] = [:]
    /// Workspaces with windows, on-screen first — the manifold's order.
    private(set) var order: [String] = []
    private var snapshot: OverlaySnapshot?
    private let text: (UInt32) -> String?
    private let textHash: (UInt32) -> Int?
    /// True while the user is away from the keyboard: the only time a
    /// background call is worth its tokens, since the recap is read on return.
    private let quiet: () -> Bool
    private let runner: any AskRunning
    private let wait: (TimeInterval) async throws -> Void
    private var inFlight: [String: Fingerprint] = [:]
    private var activeCall: UUID?
    private var pendingRefresh: Task<Void, Never>?
    private var lastCallEnded = Date.distantPast

    /// Fires whenever rows may have changed (a call started or landed).
    package var onUpdated: (() -> Void)?
    var isRefreshing: Bool { !inFlight.isEmpty }

    package convenience init(
        text: @escaping (UInt32) -> String?,
        textHash: @escaping (UInt32) -> Int?,
        quiet: @escaping () -> Bool,
        ledger: AskLedger
    ) {
        self.init(text: text, textHash: textHash, quiet: quiet, runner: AskRunner(ledger: ledger))
    }

    init(text: @escaping (UInt32) -> String?, textHash: @escaping (UInt32) -> Int?, quiet: @escaping () -> Bool,
         preferences: UserDefaults = .standard, runner: any AskRunning,
         now: @escaping @Sendable () -> MonitoringBurst.Instant = { .now },
         sleepUntil: @escaping @MainActor (MonitoringBurst.Instant) async throws -> Void = {
             // Revoke an active call promptly, even if nobody reads the cache at expiry.
             try await Task.sleep(until: $0, tolerance: .zero, clock: .continuous)
         },
         wait: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.text = text
        self.textHash = textHash
        self.quiet = quiet
        self.runner = runner
        self.wait = wait
        self.now = now
        self.sleepUntil = sleepUntil
        // Discard the sticky setting so a downgrade cannot restore monitoring.
        preferences.removeObject(forKey: "whatsUpMonitoringEnabledOpenAI")
    }

    deinit {
        expiry?.cancel()
        burst?.revoke()
    }

    /// Only the confirmation in the menu can start a burst.
    package func setEnabled(_ enabled: Bool) {
        guard enabled else { stop(); return }
        guard !isEnabled else { return }
        let current = MonitoringBurst(now: now)
        burst = current
        expiry = Task { @MainActor [weak self, sleepUntil] in
            // An explicit request can move the deadline while this task is asleep.
            while let next = current.deadline, !Task.isCancelled {
                do { try await sleepUntil(next) } catch { break }
            }
            if self?.burst === current { self?.stop() }
        }
        refingerprint()
        scheduleBackgroundRefresh()
        onUpdated?()
    }

    /// Once per typed or spoken request, before any asynchronous screen pass.
    /// The caller can check the original burst again when that pass completes.
    package func requestIndex() -> MonitoringBurst? {
        guard let burst else { return nil }
        guard burst.extend() else { stop(); return nil }
        return burst
    }

    private func stop() {
        guard let burst else { return }
        burst.revoke()
        self.burst = nil
        expiry?.cancel()
        expiry = nil
        pendingRefresh?.cancel()
        pendingRefresh = nil
        activeCall = nil
        runner.cancel()
        inFlight = [:]
        entries = [:]
        order = []
        onUpdated?()
    }

    // MARK: - Told by the window manager

    package func noteSnapshot(_ snap: OverlaySnapshot) {
        snapshot = snap
        guard isEnabled else { return }
        refingerprint()
        scheduleBackgroundRefresh()
    }

    package func noteTextChanged() {
        guard isEnabled else { return }
        refingerprint()
        scheduleBackgroundRefresh()
    }

    /// An idle pass observes the normal call gap and keyboard activity.
    package func refreshNow() { refreshDue() }

    /// Resume a forced screen pass only for the interval that requested it.
    package func refresh(after request: MonitoringBurst) {
        guard burst === request else { return }
        refreshDue(force: true)
    }

    /// One reading of the deadline governs the entire display. Checking it
    /// again mid-render could clear the cache, redraw, then publish stale rows.
    package struct Report {
        package let minutes: Int
        package let summariesAsOf: Date?
        package let rows: [Row]
        package let isRefreshing: Bool
    }

    package var report: Report? {
        guard let minutes = remainingMinutes else { return nil }
        let rows = order.map { Row(tag: $0, summary: entries[$0]?.summary, refreshing: inFlight[$0] != nil) }
        return Report(minutes: minutes, summariesAsOf: entries.values.compactMap(\.summarisedAt).max(),
                      rows: rows, isRefreshing: isRefreshing)
    }

    // MARK: - Fingerprints

    private func refingerprint() {
        guard let snap = snapshot else { return }
        var present: [(String, [OverlayWindowEntry])] = []
        for s in snap.screens where !s.windows.isEmpty { present.append((s.workspaceTag, s.windows)) }
        for w in snap.hiddenWorkspaces where !w.windows.isEmpty { present.append((w.tag, w.windows)) }
        order = present.map(\.0)
        var next: [String: Entry] = [:]
        for (tag, windows) in present {
            let fp = Self.fingerprint(windows, textHash: textHash)
            if var e = entries[tag] {
                if e.fingerprint.structure != fp.structure {
                    e.staleness = .structureChanged
                } else if e.fingerprint.text != fp.text, e.staleness == .fresh {
                    e.staleness = .textChanged
                }
                e.fingerprint = fp
                next[tag] = e
            } else {
                next[tag] = Entry(summary: nil, summarisedAt: nil, fingerprint: fp, staleness: .structureChanged)
            }
        }
        entries = next
    }

    static func fingerprint(_ windows: [OverlayWindowEntry], textHash: (UInt32) -> Int?) -> Fingerprint {
        var s = Hasher(), t = Hasher()
        for w in windows.sorted(by: { $0.windowId < $1.windowId }) {
            s.combine(w.windowId)
            s.combine(w.appName)
            t.combine(w.windowId)
            t.combine(w.title)
            t.combine(textHash(w.windowId))
        }
        return Fingerprint(structure: s.finalize(), text: t.finalize())
    }

    /// Workspaces worth a call: window-set changes always, text changes
    /// once the summary is `textRefreshAge` old (or there is none).
    func due(at now: Date = Date()) -> Set<String> {
        guard isEnabled else { return [] }
        return Set(entries.compactMap { tag, e in
            guard inFlight[tag] == nil else { return nil }
            switch e.staleness {
            case .fresh: return nil
            case .structureChanged: return tag
            case .textChanged:
                guard let at = e.summarisedAt else { return tag }
                return now.timeIntervalSince(at) >= Self.textRefreshAge ? tag : nil
            }
        })
    }

    // MARK: - Calls

    /// Trailing debounce: the last event in a burst wins. Only while the
    /// user is away: at the keyboard they get the cache and its date.
    private func scheduleBackgroundRefresh() {
        guard isEnabled, quiet() else { return }
        schedule(after: Self.quietPeriod)
    }

    private func schedule(after delay: TimeInterval) {
        pendingRefresh?.cancel()
        let wait = self.wait
        pendingRefresh = Task { @MainActor [weak self] in
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pendingRefresh = nil
            self.refreshDue()
        }
    }

    private func refreshDue(force: Bool = false) {
        guard isEnabled, let burst, force || quiet(), !isRefreshing, let snap = snapshot else { return }
        let tags = due()
        guard !tags.isEmpty else { return }
        let wait = Self.minGap - Date().timeIntervalSince(lastCallEnded)
        if wait > 0, !force {
            schedule(after: wait)
            return
        }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        let manifold = Ask.manifold(question: WhatsUp.question, snapshot: snap, text: text, only: tags,
                                    budget: Self.textBudget, perWindow: Self.textPerWindow)
        guard self.burst === burst, isEnabled else { return }
        for tag in tags { inFlight[tag] = entries[tag]?.fingerprint }
        let call = UUID()
        activeCall = call
        runner.onFinished = { [weak self] outcome in
            guard let self, self.isEnabled, self.activeCall == call else { return }
            self.activeCall = nil
            self.finished(outcome)
        }
        runner.start(WhatsUp.request(for: manifold, during: burst))
        onUpdated?()
    }

    private func finished(_ outcome: Ask.Outcome) {
        lastCallEnded = Date()
        let asked = inFlight
        inFlight = [:]
        if case .answered(.workspaces(let summaries, _)) = outcome {
            apply(summaries, asked: asked)
        }
        // On any failure the entries stay stale; the next report retries.
        onUpdated?()
        if !due().isEmpty { scheduleBackgroundRefresh() }
    }

    /// Fold an answer in. Every asked workspace counts as answered — one the
    /// model left out gets no summary, or it would be due again on the next
    /// report, forever. A workspace whose fingerprint moved during the call
    /// keeps its new summary and is stale by what moved: a changed window
    /// set is due at once, changed text waits for the age gate. (It cannot
    /// stay at its initial staleness: parked windows are read a dozen at a
    /// time while a call is in flight, and that would ask again every time.)
    func apply(_ summaries: [WhatsUp.Summary], asked: [String: Fingerprint], at now: Date = Date()) {
        guard isEnabled else { return }
        let byTag = Dictionary(summaries.map { ($0.tag, $0) }, uniquingKeysWith: { a, _ in a })
        for (tag, fp) in asked {
            guard var e = entries[tag] else { continue }
            if let s = byTag[tag] { e.summary = s }
            e.summarisedAt = now
            if e.fingerprint == fp {
                e.staleness = .fresh
            } else if e.fingerprint.structure != fp.structure {
                e.staleness = .structureChanged
            } else {
                e.staleness = .textChanged
            }
            entries[tag] = e
        }
    }
}
