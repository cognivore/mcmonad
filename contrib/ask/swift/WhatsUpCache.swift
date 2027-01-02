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
        /// Window ids, their owning processes and their apps.
        let structure: Int
        /// Titles and recognised text.
        let text: Int

        func change(from earlier: Self) -> Staleness {
            if structure != earlier.structure { return .structureChanged }
            return text == earlier.text ? .fresh : .textChanged
        }
    }

    enum Staleness: Comparable {
        case fresh
        case textChanged
        case structureChanged
    }

    struct Entry: Equatable {
        var summary: WhatsUp.Summary?
        var summarisedAt: Date?
        var fingerprint: Fingerprint
        var staleness: Staleness = .structureChanged
    }

    /// One monitoring grant owns its cache and work. Only the cooldown
    /// and the latest desktop snapshot carry over to another grant.
    private struct Session: Sendable {
        let burst: MonitoringBurst
        let expiry: Task<Void, Never>
        var pendingRefresh: Task<Void, Never>?
        var call: (id: UUID, asked: [String: Fingerprint])?
        var entries: [String: Entry] = [:]
        var order: [String] = []

        func end() {
            burst.revoke()
            pendingRefresh?.cancel()
            expiry.cancel()
        }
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
    private var session: Session?
    private var observation: UInt64 = 0
    private let now: @Sendable () -> MonitoringBurst.Instant
    private let sleepUntil: @MainActor (MonitoringBurst.Instant) async throws -> Void

    /// A due timer can be waiting its turn on the main actor after wake.
    package var remainingMinutes: Int? {
        guard let burst = session?.burst else { return nil }
        guard let minutes = burst.remainingMinutes else { stop(); return nil }
        return minutes
    }
    package var isEnabled: Bool { remainingMinutes != nil }
    var entries: [String: Entry] { session?.entries ?? [:] }
    /// Workspaces with windows, on-screen first — the manifold's order.
    var order: [String] { session?.order ?? [] }
    private var snapshot: OverlaySnapshot?
    private let text: (UInt32) -> String?
    private let textHash: (UInt32) -> Int?
    /// True while the user is away from the keyboard: the only time a
    /// background call is worth its tokens, since the recap is read on return.
    private let quiet: () -> Bool
    private let runner: any AskRunning
    private let wait: (TimeInterval) async throws -> Void
    private var lastCallEnded: MonitoringBurst.Instant?

    /// Fires whenever rows may have changed (a call started or landed).
    package var onUpdated: (() -> Void)?
    var isRefreshing: Bool { session?.call != nil }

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
        session?.end()
    }

    /// Only the confirmation in the menu can start a burst.
    package func setEnabled(_ enabled: Bool) {
        guard enabled else { stop(); return }
        guard !isEnabled, session == nil else { return }
        let current = MonitoringBurst(now: now)
        session = Session(burst: current, expiry: Task { @MainActor [weak self, sleepUntil] in
            // An explicit request can move the deadline while this task is asleep.
            while let next = current.deadline, !Task.isCancelled {
                do { try await sleepUntil(next) } catch { break }
            }
            if self?.session?.burst === current { self?.stop() }
        })
        noteTextChanged()
        if session?.burst === current { onUpdated?() }
    }

    /// Once per typed or spoken request, before any asynchronous screen pass.
    /// The caller can check the original burst again when that pass completes.
    package func requestIndex() -> MonitoringBurst? {
        guard let burst = session?.burst else { return nil }
        guard burst.extend() else { stop(); return nil }
        return burst
    }

    private func stop() {
        guard let ended = session else { return }
        session = nil
        ended.end()
        runner.cancel()
        if session == nil { onUpdated?() }
    }

    // MARK: - Told by the window manager

    package func noteSnapshot(_ snap: OverlaySnapshot) {
        snapshot = snap
        noteTextChanged()
    }

    /// An idle pass observes the normal call gap and keyboard activity.
    package func refreshNow() { refreshDue() }

    /// Resume a forced screen pass only for the interval that requested it.
    package func refresh(after request: MonitoringBurst) {
        guard session?.burst === request else { return }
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
        guard let minutes = remainingMinutes, let session else { return nil }
        let rows = session.order.map {
            Row(tag: $0, summary: session.entries[$0]?.summary, refreshing: session.call?.asked[$0] != nil)
        }
        return Report(minutes: minutes, summariesAsOf: session.entries.values.compactMap(\.summarisedAt).max(),
                      rows: rows, isRefreshing: session.call != nil)
    }

    // MARK: - Fingerprints

    package func noteTextChanged() {
        guard isEnabled, let burst = session?.burst, let snap = snapshot else { return }
        // A textHash callback can report a newer snapshot synchronously.
        // Only the innermost observation can publish its results.
        observation &+= 1
        let reading = observation
        let present = snap.occupied
        var next: [String: Entry] = [:]
        for (tag, _, windows) in present {
            let fp = Self.fingerprint(windows) { id in
                observation == reading && burst.permitsSend ? textHash(id) : nil
            }
            guard observation == reading else { return }
            var entry = entries[tag] ?? Entry(fingerprint: fp)
            entry.staleness = max(entry.staleness, fp.change(from: entry.fingerprint))
            entry.fingerprint = fp
            next[tag] = entry
        }
        guard session?.burst === burst, isEnabled else { return }
        session?.order = present.map(\.tag)
        session?.entries = next
        schedule()
    }

    static func fingerprint(_ windows: [OverlayWindowEntry], textHash: (UInt32) -> Int?) -> Fingerprint {
        var s = Hasher(), t = Hasher()
        for w in windows.sorted(by: { ($0.windowId, $0.pid) < ($1.windowId, $1.pid) }) {
            s.combine(w.windowId)
            s.combine(w.pid)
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
        guard isEnabled, let session else { return [] }
        return Set(session.entries.compactMap { tag, e in
            guard session.call?.asked[tag] == nil else { return nil }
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

    // The idle check can itself start a call or revoke consent.
    private func available(force: Bool = false) -> MonitoringBurst? {
        guard let burst = session?.burst, !isRefreshing, force || quiet(),
              session?.burst === burst, !isRefreshing, isEnabled else { return nil }
        return burst
    }

    /// The last idle event wins. At the keyboard we show the cache and its date.
    private func schedule(after delay: TimeInterval = WhatsUpCache.quietPeriod) {
        guard let burst = available() else { return }
        session?.pendingRefresh?.cancel()
        let wait = self.wait
        session?.pendingRefresh = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self, self.session?.burst === burst else { return }
            self.session?.pendingRefresh = nil
            self.refreshDue()
        }
    }

    private func refreshDue(force: Bool = false) {
        guard let burst = available(force: force), let snap = snapshot else { return }
        let tags = due()
        guard !tags.isEmpty else { return }
        if !force, let lastCallEnded {
            let left = Self.minGap - lastCallEnded.duration(to: now()) / .seconds(1)
            if left > 0 { return schedule(after: left) }
        }
        session?.pendingRefresh?.cancel()
        session?.pendingRefresh = nil

        // Reserve the batch before reading text. An update from a reader
        // belongs to the next batch, even if it arrives on this stack.
        let id = UUID()
        let asked = entries.filter { tags.contains($0.key) }.mapValues(\.fingerprint)
        session?.call = (id, asked)
        let manifold = Ask.manifold(question: WhatsUp.question, snapshot: snap, text: { window in
            session?.call?.id == id && burst.permitsSend ? text(window) : nil
        }, only: tags, budget: Self.textBudget, perWindow: Self.textPerWindow)
        guard session?.call?.id == id, isEnabled else { return }
        runner.onFinished = { [weak self] in self?.finished($0, id: id) }
        runner.start(WhatsUp.request(for: manifold, during: burst))
        if session?.call?.id == id { onUpdated?() }
    }

    private func finished(_ outcome: Ask.Outcome, id: UUID) {
        guard let call = session?.call, call.id == id, isEnabled else { return }
        session?.call = nil
        lastCallEnded = now()
        if case .answered(.workspaces(let summaries, _)) = outcome {
            apply(summaries, asked: call.asked)
        }
        onUpdated?()
        if !due().isEmpty { schedule() }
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
            guard var e = session?.entries[tag] else { continue }
            if let s = byTag[tag] { e.summary = s }
            e.summarisedAt = now
            e.staleness = e.fingerprint.change(from: fp)
            session?.entries[tag] = e
        }
    }
}
