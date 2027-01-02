import MCWindowModel
import MCCapture
import AppKit
import Carbon
import ScreenCaptureKit
import os

// AI-assisted update (text history: reading only what changed, looks while the
// user works, the day's history): model claude-opus-5-5; reasoning effort
// unavailable (not exposed by the harness).

/// An in-memory index of the text on every window the WM manages — the
/// displayed ones and the ones parked on hidden workspaces — read off their
/// pixels with Vision, so the launcher can search inside windows and the
/// "where is" / "what's up" questions can cite their contents, and of what
/// they said over the last day (`TextHistory`).
///
/// Captures are `CGImage`s that die with the cycle; the index keeps text,
/// and per window only hashes of its last capture's pixel strips, in
/// memory, and never logs, persists or sends them over IPC. Cloud
/// disclosure is separate: an explicitly confirmed launcher search, or
/// explicitly enabled What's up monitoring, may send excerpts to Claude.
/// The brain only ever says whether local indexing is on or off.
///
/// Capture is ScreenCaptureKit's per-window screenshot (the window's own
/// buffer, so a covered or parked window reads just like a visible one),
/// never the `screencapture` tool (which writes a file). A window is read
/// the way ocr-predictor reads a screen (`WindowPage`): its text is
/// believed while its pixels stay the same, and only the lines whose pixels
/// changed are read again; a scroll moves the lines it carried. A look at a
/// window that did not change costs a capture and a hash, no recognition.
///
/// Windows are looked at in two ways, never more often than the user's
/// work warrants:
///   * while the user works: when the input to the focused window is
///     intense (`InputPulse`), that window is looked at, and again at most
///     once every `GlancePolicy.every` while it keeps getting it — wherever
///     it is by then;
///   * when the user steps away: after `idleAfter` without input, one pass
///     over every window (displayed first, then parked), `readsPerStep`
///     windows that changed at a time, then rest until the user has been
///     back and gone quiet again. A launcher query starting with "!" runs
///     a pass at once.
/// No window of the app holding secure input (a password is being typed) is
/// read, and nothing is read while the display sleeps unless asked with "!".
@MainActor
package final class ScreenIndex {
    private let executableReplaced: () -> Bool

    package init(executableReplaced: @escaping () -> Bool) {
        self.executableReplaced = executableReplaced
    }

    nonisolated private static let logger = Logger(subsystem: "com.mcmonad.core", category: "ScreenIndex")

    /// Why the index may have nothing to say. `denied` is the only state
    /// that needs the user (the launcher's hint says what to do).
    package enum Availability: Equatable {
        case disabled
        case denied
        case ready
    }

    /// One window's current reading.
    package struct Entry {
        package let text: String
        /// `text.lowercased()`, kept because it is the hot path of search.
        package let lower: String
        /// Changes when the words change; the "what's up" cache keys on it.
        package let textHash: Int
    }

    package static let idleAfter: TimeInterval = 180
    /// How often the input counters are sampled and due looks are taken.
    static let tick: TimeInterval = 5
    /// Windows that needed reading, per step of a pass.
    static let readsPerStep = 3
    /// Pixels one look may hand to Vision. Accurate recognition costs about
    /// 0.16 CPU-µs a pixel on this class of Mac (a 3000 × 1800 window, all
    /// of it, is 0.87 CPU-s; one changed line about 30 ms). A pass reads a
    /// window whole if it must; a look while the user works reads at most a
    /// third of a CPU-second and leaves the rest for its next look — except
    /// a window it has never read or that was resized, which it reads whole.
    nonisolated static let passBudget = 24_000_000
    nonisolated static let glanceBudget = 2_000_000
    /// How often the history forgets what is more than a day old.
    static let pruneEvery: TimeInterval = 300

    package private(set) var availability: Availability = .disabled
    private typealias Reading = (page: WindowPage, entry: Entry)

    /// A disabled index retains neither text nor evidence of earlier reads.
    private struct Session {
        var readings: [UInt32: Reading] = [:]
        var scheduled = false
        var history = TextHistory()
        var pulse = InputPulse()
        var policy = GlancePolicy()
        /// Unambiguous windows in screen-first order.
        var order: [UInt32] = []
        var focused: UInt32?
        /// Each managed window's process, to know which belong to the app that
        /// holds secure input.
        var pids: [UInt32: Int32] = [:]
        /// The running pass: windows not yet looked at, displayed first.
        var pass: [UInt32] = []
        var forced = false
        /// The user's last input as of the pass that ran last; the next idle
        /// pass waits for input after it.
        var passInputMark: Date?
        var lastPassEnded: Date?
        var lastGlance: Date?
        var lastPrune = Date.distantPast
        /// Since when the preflight has said "not granted", without a break. A
        /// deploy replaces and re-signs the bundle under the still-running old
        /// daemon, whose preflight then fails for a while before the launcher
        /// kills it; acting on one failed check turned every deploy into a
        /// system prompt. Cycles now come every few seconds, so the grace is a
        /// time, not a count.
        var deniedSince: ContinuousClock.Instant?
    }
    private var session = Session()
    var history: TextHistory { session.history }
    var lastGlance: Date? { session.lastGlance }
    package var lastPassEnded: Date? { session.lastPassEnded }

    private var periodic: Timer?
    /// A read holds only the IDs that still belong to its original
    /// owners. Revocation is permanent for the duration of this read.
    private var inFlight: Set<UInt32>?
    private var openedSettings = false
    private var noticedReplacement = false
    private static let deniedFor: Duration = .seconds(90)

    /// Fires after a cycle that changed at least one entry, and after every
    /// step of a forced pass so the launcher can show it moving.
    package var onUpdated: (() -> Void)?
    /// Fires when a pass has looked at every window; true for a forced one.
    package var onPassEnded: ((Bool) -> Void)?

    package var isEnabled: Bool { availability != .disabled }
    /// Windows the running pass has still to look at.
    package var passRemaining: Int { session.pass.count }

    package func entry(for windowId: UInt32) -> Entry? { session.readings[windowId]?.entry }

    /// One line for the menubar.
    package var status: String {
        switch availability {
        case .disabled: return "off"
        case .denied: return "needs Screen Recording"
        case .ready:
            let last = [lastGlance, lastPassEnded].compactMap { $0 }.max().map { "last read \(Self.hhmm($0))" } ?? "nothing read yet"
            return "\(session.readings.count) windows · \(history.lineCount) lines from the last day · \(last) · reads a window you work in at most every \(Int(GlancePolicy.every / 60)) min, all after \(Int(Self.idleAfter / 60)) min without input"
        }
    }

    package nonisolated static func hhmm(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
    }

    /// Seconds since the user last touched keyboard or mouse.
    package nonisolated static func secondsSinceInput() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Windows that may not be read now: those of the app holding secure
    /// input (a password is being typed), as the session names it; every
    /// window when secure input is on and no app is named.
    private func guardedWindows() -> Set<UInt32> {
        guard IsSecureEventInputEnabled() else { return [] }
        let metadata = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard let pid = (metadata?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 else {
            return Set(session.order)
        }
        return Set(session.pids.filter { $0.value == pid }.keys)
    }

    /// The HID system's running counts of keys, clicks and scroll steps.
    nonisolated static func inputCounts() -> InputPulse.Counts {
        func n(_ t: CGEventType) -> UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: t) }
        return InputPulse.Counts(keys: n(.keyDown),
                                 clicks: n(.leftMouseDown) &+ n(.rightMouseDown) &+ n(.otherMouseDown),
                                 scrolls: n(.scrollWheel))
    }

    // MARK: - Control (from the brain and the launcher)

    package func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        if on {
            availability = .ready
            periodic = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.tickInput() }
            }
            Self.logger.info("screen index enabled")
            requestSoon(after: 0.5)
        } else {
            availability = .disabled
            periodic?.invalidate()
            periodic = nil
            inFlight?.removeAll()
            session = Session()
            Self.logger.info("screen index disabled; memory cleared")
        }
    }

    /// The brain's view of every window it manages. Pages for windows gone
    /// from every workspace are dropped (their history stays, as closed, for
    /// a day); the rest stay until re-read. Titles go into the history.
    package func noteSnapshot(_ snapshot: OverlaySnapshot) {
        guard isEnabled else { return }
        let windows = snapshot.uniqueWindows
        let current = Dictionary(uniqueKeysWithValues: windows.map { ($0.window.windowId, $0.window.pid) })
        let kept = Set(current.keys.filter { session.pids[$0] == current[$0] })
        session.pids = current
        session.order = windows.map(\.window.windowId)
        session.focused = snapshot.screens.lazy.flatMap(\.windows).first { $0.isFocused && current[$0.windowId] != nil }?.windowId
        session.history.noteWindows(windows.map { w, tag in (w.windowId, w.pid, w.appName ?? "?", w.title ?? "", tag) }, at: Date())
        for id in session.readings.keys where !kept.contains(id) { session.readings[id] = nil }
        session.policy.keep(only: kept)
        session.pass.removeAll { !kept.contains($0) }
        inFlight?.formIntersection(kept)
    }

    /// A "!" query: look at every window now, whatever the user is doing.
    package func reindexNow() {
        guard isEnabled else { return }
        inFlight?.removeAll()
        session.pass = session.order
        session.forced = true
        session.passInputMark = Date()
        requestSoon(after: 0)
    }

    /// Run a cycle soon, coalescing bursts into one.
    package func requestSoon(after delay: TimeInterval = 0.8) {
        guard let periodic, !session.scheduled else { return }
        session.scheduled = true
        Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, self.periodic === periodic else { return }
            self.session.scheduled = false
            await self.cycle()
        }
    }

    /// Every `tick`: how hard the user is working, and in which window.
    /// Counts only; then a cycle, which looks at whatever is due.
    private func tickInput() {
        guard isEnabled else { return }
        let now = Date()
        let score = session.pulse.note(Self.inputCounts(), at: now)
        if let f = session.focused {
            if Self.secondsSinceInput() < Self.tick { session.history.noteInput(f, at: now) }
            if InputPulse.isIntense(score) { session.policy.noteIntense(f, at: now) }
        }
        if now.timeIntervalSince(session.lastPrune) >= Self.pruneEvery {
            session.lastPrune = now
            session.history.prune(now: now)
        }
        requestSoon(after: 0)
    }

    /// What the history says about `windows` for a question with `terms`.
    package func evidence(windows: [UInt32], terms: [String], budget: Int) -> (windows: [UInt32: HistoryEvidence.ForWindow], closed: [HistoryEvidence.Closed]) {
        let onScreen: (UInt32) -> Set<String> = { [readings = session.readings] id in
            Set((readings[id]?.page.rows ?? []).map(TextHistory.key))
        }
        return HistoryEvidence.select(session.history, windows: windows, onScreen: onScreen, terms: terms,
                                      budget: budget, clock: Self.hhmm)
    }

    // MARK: - One step

    private func cycle() async {
        guard isEnabled, inFlight == nil else { return }
        let idle = Self.secondsSinceInput()
        let lastInput = Date(timeIntervalSinceNow: -idle)
        let awake = CGDisplayIsAsleep(CGMainDisplayID()) == 0
        let idlePass = awake && idle >= Self.idleAfter
        if session.pass.isEmpty, !session.forced, idlePass,
           session.passInputMark.map({ lastInput.timeIntervalSince($0) > 1 }) ?? true {
            // An idle pass starts once the user has been quiet for
            // `idleAfter` and has been back since the last pass began. The
            // last-input instant is recomputed each tick from a running
            // idle counter, so it drifts by milliseconds; a second's
            // tolerance keeps that drift from counting as a return.
            session.passInputMark = lastInput
            session.pass = session.order
            if !session.pass.isEmpty {
                Self.logger.info("screen index: idle pass over \(self.session.pass.count, privacy: .public) windows")
            }
        }
        // A pass goes on while the user stays away and the display is awake
        // (or at once for "!"); otherwise the window they work in, if it is
        // due. No window of the app holding secure input is read either way.
        let guarded = guardedWindows()
        let inPass = session.forced || (idlePass && !session.pass.isEmpty)
        let ids: [UInt32]
        if inPass {
            if !guarded.isEmpty { session.pass.removeAll { guarded.contains($0) } }
            guard !session.pass.isEmpty else { endPass(); return }
            ids = session.pass
        } else {
            guard awake, let id = session.policy.due(at: Date(), preferring: session.focused, skip: guarded) else { return }
            ids = [id]
        }

        // Only now, with something to read, ask whether reading is allowed.
        // A deploy replaced the bundle under this process: TCC no longer
        // recognises it and the launcher restarts it shortly. Nothing it
        // could ask for now would be about a grant that was lost.
        if executableReplaced() {
            if !noticedReplacement {
                noticedReplacement = true
                Self.logger.info("executable replaced on disk; index paused until the restart")
            }
            if session.forced { endPass(completed: false) }
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            let since = session.deniedSince ?? .now
            session.deniedSince = since
            if since.duration(to: .now) >= Self.deniedFor { markDenied() }
            if session.forced { endPass(completed: false) }
            return
        }
        session.deniedSince = nil
        if availability == .denied { availability = .ready }

        await step(ids: ids, inPass: inPass) {
            await Self.look(ids: ids, pids: session.pids, readings: session.readings, displays: CaptureGeometry.attachedDisplays(),
                            budget: inPass ? Self.passBudget : Self.glanceBudget, limit: inPass ? Self.readsPerStep : 1)
        }
    }

    typealias Batch = (pages: [UInt32: (WindowPage, GlanceWork)], examined: Set<UInt32>)

    /// Only publish results for owners present throughout the asynchronous read.
    func step(ids: [UInt32], inPass: Bool, capture: () async -> Batch) async {
        guard isEnabled, inFlight == nil else { return }
        inFlight = Set(ids.filter { session.pids[$0] != nil })
        defer { inFlight = nil }
        let started = Date()
        let (looked, examined) = await capture()
        guard isEnabled, let authorised = inFlight, !authorised.isEmpty else {
            if session.forced { requestSoon(after: 0) }
            return
        }
        let now = Date()
        let known = authorised.subtracting(guardedWindows())
        var changed = false, read = 0, pixels = 0
        for (id, result) in looked where known.contains(id) {
            let (page, work) = result
            session.policy.noteGlanced(id, at: now)
            if work.reads > 0 { read += 1; pixels += work.readPixels }
            session.history.record(id, rows: work.newRows, replaced: work.replacedRows, at: now)
            let rows = page.rows
            session.history.record(id, rows: rows, at: now)
            let text = rows.joined(separator: "\n")
            if let cached = session.readings[id]?.entry, cached.text == text {
                session.readings[id] = (page, cached)
            } else {
                session.readings[id] = (page, Entry(text: text, lower: text.lowercased(), textHash: text.hashValue))
                changed = true
            }
            if let fault = work.fault {
                Self.logger.error("screen index: recognition failed: \(fault.reason, privacy: .public)")
            }
        }
        // A window looked for and not captured (gone from ScreenCaptureKit's
        // list, excluded from capture, a failed query) waits its turn like
        // one that was read: else it is due again every tick, and while it
        // is focused no other owed window is ever looked at.
        for id in (inPass ? Array(examined) : ids) where known.contains(id) && looked[id] == nil {
            session.policy.noteGlanced(id, at: now)
        }
        if !inPass, !known.isDisjoint(with: looked.keys) { session.lastGlance = now }
        if inPass {
            // Nothing examined means the window list itself failed: end the
            // pass rather than spin on it.
            if examined.isEmpty { endPass(completed: false); return }
            session.pass.removeAll { examined.contains($0) }
        }
        if read > 0 {
            let ms = Int(now.timeIntervalSince(started) * 1000)
            Self.logger.info("screen index: \(inPass ? "pass" : "look", privacy: .public) read \(read, privacy: .public) of \(looked.count, privacy: .public) window(s), \(pixels, privacy: .public) px in \(ms, privacy: .public) ms, \(self.session.pass.count, privacy: .public) left in pass")
        }
        // A progress handler can revoke this batch by disabling indexing
        // or asking for a new pass before this one announces completion.
        if changed || (inPass && session.forced) { onUpdated?() }
        guard inPass, inFlight?.isEmpty == false else { return }
        if session.pass.isEmpty {
            endPass()
        } else {
            requestSoon(after: session.forced ? 0 : 1)   // finish the pass without waiting for the tick
        }
    }

    private func endPass(completed: Bool = true) {
        let wasForced = session.forced
        session.forced = false
        session.pass.removeAll()
        if completed { session.lastPassEnded = Date() }
        Self.logger.info("screen index: \(wasForced ? "forced" : "idle", privacy: .public) pass \(completed ? "done" : "unavailable", privacy: .public)")
        onPassEnded?(wasForced)
    }

    // MARK: - Pixels → text (off the main actor)

    /// Off the main actor end to end. ScreenCaptureKit's content and
    /// windows, the captured image and Vision's observations are not
    /// Sendable, so none of them come back: each looked-at window's page,
    /// updated, and what reading it cost. Windows are looked at in order
    /// until `limit` of them needed reading; `examined` is every id looked
    /// at (a window that cannot be captured counts as examined).
    private nonisolated static func look(
        ids: [UInt32], pids: [UInt32: Int32], readings: [UInt32: Reading],
        displays: [CaptureGeometry.Display], budget: Int, limit: Int
    ) async -> Batch {
        let capture: WindowCapture
        do {
            capture = try await WindowCapture(displays: displays)
        } catch {
            logger.error("Shareable windows unavailable: \(error.localizedDescription, privacy: .private)")
            return ([:], [])
        }
        var out: [UInt32: (WindowPage, GlanceWork)] = [:]
        var examined = Set<UInt32>()
        var readCount = 0
        for id in ids {
            if readCount >= limit { break }
            examined.insert(id)
            guard let pid = pids[id], let target = WindowTarget(observed: (id, pid)) else { continue }
            let image: CGImage
            do {
                guard let captured = try await capture.image(of: target) else { continue }
                image = captured
            } catch {
                logger.debug("Capture failed for wid=\(id): \(error.localizedDescription, privacy: .private)")
                continue
            }
            var page = readings[id]?.page ?? WindowPage()
            guard let work = page.read(image, budget: budget, fullBudget: passBudget) else { continue }
            if work.reads > 0 { readCount += 1 }
            out[id] = (page, work)
        }
        return (out, examined)
    }

    private func markDenied() {
        if availability != .denied {
            availability = .denied
            Self.logger.error("Screen index needs Screen & System Audio Recording for MCMonadCore.app (System Settings ▸ Privacy & Security).")
        }
        // Sustained denial: list the app in the pane (a ScreenCaptureKit
        // query does that) and open the pane, once per process. No
        // CGRequestScreenCaptureAccess: its dialog is what a deploy's
        // dying old daemon used to pop.
        guard !openedSettings, let periodic else { return }
        openedSettings = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func stillDenied() -> Bool {
                self.periodic === periodic && self.availability == .denied &&
                !self.executableReplaced() && !CGPreflightScreenCaptureAccess()
            }
            if stillDenied() { await Self.registerInScreenRecordingPane() }
            guard stillDenied() else { self.openedSettings = false; return }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// The query is what lists the app in the pane; its result is not needed.
    private nonisolated static func registerInScreenRecordingPane() async {
        _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

}
