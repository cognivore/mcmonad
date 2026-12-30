import MCAsk
import MCAwake
import MCIndex
import MCLater
import MCLog
import MCNotice
import MCVoice
import MCWindowModel
import MCWindowServer
import AppKit
import os

// AI-assisted update (the `awake` verb: its rows, activation, icon and
// refresh): model claude-opus-5-5; reasoning effort unavailable (not exposed
// by the harness).

/// The Spotlight-style launcher.
///
/// One floating key panel with switchable **modes**, cycled with `Tab`:
///
///   * `.command` — a command runner + app launcher. Type "timer" to be asked
///     for minutes, or "timer 15 check on agents" to set it inline; type an
///     app name ("chrome", "librewolf") to launch it, or with a bang before
///     it ("!chrome") to open one more window of it on this workspace.
///   * `.window` — the fuzzy window search across every workspace; selecting a
///     row reports `(windowId, pid)` via `onFocusWindow`, wired to the same
///     `menu-focus-window` IPC path the menubar uses.
///
/// `Opt+P` opens it in `.command`, `Ctrl+Opt+P` too but with the bang already
/// there; `Opt+Shift+P` opens it in `.window`. A mic
/// button (or `⌘L`) drives voice input via `VoiceInput`: partial transcripts
/// stream into the field live, and the final transcript is interpreted as a
/// command (set a timer / launch an app / focus a window).
@MainActor
package final class SpotlightController: NSObject, NSWindowDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {

    private static let logger = Logger(
        subsystem: "com.mcmonad.core",
        category: "Spotlight"
    )

    // MARK: - Public wiring (set by Main)

    /// Supplies the freshest workspace/window snapshot at open time.
    package var snapshotProvider: (() -> OverlaySnapshot?)?

    /// Fires with (windowId, pid) when the user picks a window.
    package var onFocusWindow: ((UInt32, Int32) -> Void)?

    /// Fires when the user starts a timer (seconds, label).
    package var onStartTimer: ((TimeInterval, String) -> Void)?

    /// Fires with a workspace tag when the user picks a "what's up" row.
    package var onViewWorkspace: ((String) -> Void)?

    /// The attached displays with their current roles, for the "screen"
    /// rows (wired by Main).
    package var displays: (() -> [(AttachedDisplay, ScreenRole)])?
    /// Fires when the user gives a display a role.
    package var onSetScreenRole: ((String, ScreenRole) -> Void)?

    /// The in-memory OCR index of displayed windows (wired by Main). Read
    /// on every filter pass so a window can be found by what is written in
    /// it; its text is never copied anywhere else.
    package var screenIndex: ScreenIndex?

    /// Recency for every list the launcher shows. Focus events touch
    /// windows (Main); picks here touch whatever was picked.
    private let recentUse = RecentUse()

    package func noteFocus(_ windowId: UInt32) {
        recentUse.touch(RecentUse.window(windowId))
    }

    /// Cached per-workspace summaries, refreshed by the window manager's own
    /// reports (wired by Main). "What's up" reads it; it never waits on a call.
    package var whatsUpCache: WhatsUpCache?

    /// The "later" inbox (wired by Main). Off unless home-manager wrote its
    /// settings: then there is no Later mode and no later rows.
    package var later: LaterController?

    /// Keep awake (wired by Main); nil when MCMonadCore.app has no `awake`.
    package var awake: AwakeController?

    typealias Mode = LauncherMode

    /// The modes Tab cycles through now.
    private var availableModes: [Mode] {
        later?.isOn == true ? Mode.allCases : [.command, .window]
    }

    // MARK: - State

    private var mode: Mode = .command
    private var state: LauncherPage = .browsing

    private let appIndex = AppIndex()
    private let notice = LinkNotice()
    private let screenshotPicker = ScreenshotRegionPicker()
    private let askRunner: AskRunner
    private var approval = QuestionApproval<NSAlert>()
    private var askTicker: Timer?
    private static let askDeadline: TimeInterval = 120
    private let voice = VoiceInput()
    private var permission = VoicePermission.unknown
    private let results = LauncherResults()
    private var catalog = LauncherCatalog(apps: [], displays: [], snapshot: nil, summariesEnabled: false)

    /// The window focused before the panel opened, restored on Esc.
    private var restoreTarget: (windowId: UInt32, pid: pid_t)?
    /// That window, described for a note saved for later.
    private var laterSource: LaterSource?

    private var keyMonitor: Any?

    /// Mirror of "the search field's editor currently holds first
    /// responder", maintained on the main thread by the
    /// `controlTextDidBeginEditing`/`controlTextDidEndEditing` delegate
    /// callbacks. Read by the local key monitor's closure.
    ///
    /// `nonisolated(unsafe)` on purpose: the local monitor is always
    /// delivered on the main thread and so is every writer, so there is no
    /// real data race — but the monitor's closure must stay *non*-isolated
    /// (see `installKeyMonitor`), which means it cannot touch `@MainActor`
    /// state. A plain stored flag it can read is the whole point.
    private nonisolated(unsafe) var editorHasFocus = false

    // Observe visibility without constructing a panel when background services update.
    private weak var panel: KeyablePanel?
    private lazy var view: LauncherPanel = {
        let view = LauncherPanel(results: results)
        view.window.delegate = self
        view.searchField.delegate = self
        view.micButton.target = self
        view.micButton.action = #selector(micClicked(_:))
        results.table.dataSource = self
        results.table.delegate = self
        results.table.target = self
        results.table.doubleAction = #selector(rowDoubleClicked(_:))
        panel = view.window
        return view
    }()

    private var searchField: NSTextField { view.searchField }

    /// Its questions' receipts go to `askLedger`.
    package init(askLedger: AskLedger) {
        askRunner = AskRunner(ledger: askLedger)
        super.init()
        wireQuestions()
        wireVoice()
    }

    // MARK: - Public entry points

    /// Open in `mode`. If already open: switch to `mode` when it differs from
    /// the current one, otherwise close (pressing the same hotkey is a cancel).
    package func toggle(_ command: String) {
        switch command {
        case "new-window": toggleNewWindow()
        case "window": toggle(mode: .window)
        case "later": toggle(mode: .later)
        default: toggle(mode: .command)
        }
    }

    func toggle(mode: Mode) {
        if let panel, panel.isVisible {
            if state == .browsing, mode != self.mode {
                switchTo(mode)
            } else {
                cancel()
            }
        } else {
            show(mode: mode)
        }
    }

    private func show(mode: Mode) {
        if panel?.isVisible == true { return switchTo(mode) }
        later?.refresh()
        self.mode = availableModes.contains(mode) ? mode : .command
        self.state = .browsing
        let panel = view.window

        appIndex.refreshIfStale()
        catalog = LauncherCatalog(apps: appIndex.apps, displays: displays?() ?? [],
                                  snapshot: snapshotProvider?(), summariesEnabled: whatsUpCache?.isEnabled == true)
        // "At a given moment": re-read the displayed windows as the launcher opens.
        screenIndex?.requestSoon(after: 0)

        restoreTarget = WindowFocus.frontmostFocusedWindow()
        laterSource = restoreTarget.flatMap { later?.describe(windowId: $0.windowId, pid: $0.pid) }

        searchField.stringValue = ""
        applyModeChrome()
        applyFilter("")
        view.positionAtPointer()

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        installKeyMonitor()
        // Voice starts on open. A keystroke or dismissal ends it.
        beginVoice()
    }

    func hide() {
        stopVoice()
        cancelApproval()
        leaveQuestion()
        removeKeyMonitor()
        panel?.orderOut(nil)
    }

    /// Open on the Later list (the menu-bar item), at one bead if given.
    package func showLater(at id: BeadID?) {
        guard later?.isOn == true else { return }
        show(mode: .later)
        if let id { openLaterBead(id) }
    }

    /// Command mode with the bang already typed, before whatever else is.
    /// The same hotkey again closes the launcher.
    func toggleNewWindow() {
        var typed = ""
        if panel?.isVisible == true, state == .browsing, mode == .command {
            typed = searchField.stringValue
            if typed.hasPrefix("!") { return cancel() }
        }
        show(mode: .command, typing: "!" + typed)
    }

    /// Open in `mode` with `text` already typed, the caret after it.
    package func showCommand(_ text: String) {
        show(mode: .command, typing: text)
    }

    package func showWindowSearch() {
        show(mode: .window)
    }

    func show(mode: Mode, typing text: String) {
        show(mode: mode)
        searchField.stringValue = text
        searchField.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        applyFilter(text)
    }

    /// Dismiss having chosen something: don't restore prior focus.
    private func finish() {
        restoreTarget = nil
        hide()
    }

    /// Dismiss without choosing: hand focus back to the previously-focused
    /// window. In timerPrompt, the first Esc just returns to command browsing.
    private func cancel() {
        if state == .timerPrompt {
            state = .browsing
            searchField.stringValue = ""
            applyModeChrome()
            applyFilter("")
            return
        }
        if state.isQuestion {
            // First Esc leaves the question, keeping its text to edit.
            leaveQuestion()
            state = .browsing
            applyModeChrome()
            applyFilter(searchField.stringValue)
            panel?.makeFirstResponder(searchField)
            return
        }
        if case .laterBead = state {
            backToLaterList()
            return
        }
        dismissRestoringFocus()
    }

    /// Close the panel and hand focus back to the window it opened over.
    private func dismissRestoringFocus() {
        let target = restoreTarget
        restoreTarget = nil
        hide()
        if let target {
            WindowFocus.focus(windowId: target.windowId, pid: target.pid)
        }
    }

    // MARK: - Mode chrome

    private func cycleMode(forward: Bool) {
        // Tab always returns to the top-level browsing state.
        let modes = availableModes
        switchTo(forward ? mode.next(among: modes) : mode.prev(among: modes))
    }

    /// Switch to a top-level mode, resetting any sub-prompt and the query.
    private func switchTo(_ newMode: Mode) {
        // Menu commands and global shortcuts can replace the search while
        // its confirmation sheet is up, even when the field cannot be edited.
        if approval.isOpen {
            cancelApproval()
            installKeyMonitor()
        }
        leaveQuestion()
        state = .browsing
        mode = availableModes.contains(newMode) ? newMode : .command
        searchField.stringValue = ""
        applyModeChrome()
        applyFilter("")
        panel?.makeFirstResponder(searchField)
        // Keep voice live across mode switches (no-op if already listening).
        beginVoice()
    }

    private func applyModeChrome() {
        view.showHeading(for: state, mode: mode)
        updateHint()
    }

    private func updateHint() {
        view.hintLabel.stringValue = state.hint(
            mode: mode, availableModes: availableModes, voiceDenied: permission == .denied,
            listening: voice.isListening, screenDenied: screenIndex?.availability == .denied, now: Date()
        )
    }

    // MARK: - Filtering

    private var inbox: LauncherInbox? {
        guard let later, later.isOn else { return nil }
        return LauncherInbox(snapshot: later.snapshot, problem: later.problem, source: laterSource, now: Date())
    }

    private func applyFilter(_ raw: String, preservingSelection: Bool = false) {
        let rows: [LauncherRow]
        switch state {
        case .timerPrompt:
            let field = raw.trimmingCharacters(in: .whitespaces)
            if let countdown = Countdown(field) {
                rows = [.timer(.start(countdown))]
            } else {
                rows = [.hint("Type minutes, e.g. “15 check on agents”")]
            }
        case .indexing, .asking, .answered, .summaries:
            return
        case .laterBead(let id, _):
            rows = inbox?.actions(id) { later?.originAlive($0) == true }
                ?? [.hint("That bead is no longer open. Esc goes back to the list.")]
        case .browsing:
            rows = browsingRows(LauncherQuery(raw, summariesEnabled: whatsUpCache?.isEnabled == true))
        }
        results.replace(rows, preservingSelection: preservingSelection)
    }

    private func browsingRows(_ query: LauncherQuery) -> [LauncherRow] {
        let inbox = self.inbox
        var rows = query.builtin.map { [$0] } ?? []
        rows += inbox?.commands(query.text) ?? []
        rows += awakeItems(query.text)
        switch mode {
        case .command:
            rows += query.commands(in: catalog, saved: inbox?.searchable ?? [], recent: recentUse)
        case .window:
            rows += query.ranked(catalog.windows, recent: recentUse) { id in
                screenIndex?.entry(for: id).map { ($0.text, $0.lower) }
            }
        case .later:
            rows += inbox?.list(query, recent: recentUse)
                ?? [.hint("This mcmonad is built without the later inbox: set services.mcmonad.later in home-manager.")]
        }
        return rows
    }

    /// `awake …`: the running session and Stop, or awake's own answer for
    /// the length typed (asked in the background; the rows refresh when it
    /// comes). Only a length awake said it would run can be chosen.
    private func awakeItems(_ q: String) -> [LauncherRow] {
        guard let awake, let length = AwakeVerb.words(in: q) else { return [] }
        if awake.isRunning {
            return [LauncherRow(title: "Stop keeping awake — \(awake.report?.line ?? "starting…")",
                         action: .stopAwake, haystack: AwakeVerb.verb)]
        }
        var rows: [LauncherRow]
        if length.isEmpty {
            rows = [.hint("Keep awake: type how long — awake 30, awake 2h, awake 1h30m")]
        } else {
            switch awake.preview(length) {
            case .asking:
                rows = [.hint("Keep awake \(length): asking awake…")]
            case .answer(let r) where r.phase == .ready:
                rows = [LauncherRow(title: "Keep awake \(r.line) — locks the screen now",
                             action: .startAwake(length: length), haystack: AwakeVerb.verb)]
            case .answer(let r):
                rows = [.hint("Keep awake \(length): \(r.line)")]
            case .unreadable(let why):
                rows = [.hint("Keep awake \(length): \(why)")]
            }
        }
        if let outcome = awake.outcome {
            rows.append(.hint("Last session: \(outcome)"))
        }
        return rows
    }

    /// The screen index changed while the launcher may be open: show a
    /// forced pass moving, or re-rank a live window search unless the user
    /// has moved the selection.
    package func screenIndexUpdated() {
        guard panel?.isVisible == true else { return }
        if case .indexing = state, let left = screenIndex?.passRemaining, left > 0 {
            view.appendTranscript("· \(left) windows left\n")
            return
        }
        guard state == .browsing, mode == .window, !searchField.stringValue.isEmpty,
              !results.selectionMoved else { return }
        applyFilter(searchField.stringValue)
    }

    /// awake answered a preview: redraw its rows if they are on screen.
    package func awakeUpdated() {
        guard let panel, panel.isVisible, state == .browsing,
              AwakeVerb.words(in: searchField.stringValue) != nil else { return }
        applyFilter(searchField.stringValue, preservingSelection: true)
    }

    /// The inbox changed: redraw whatever shows it, keeping the selection
    /// where it still lands on a row that can be chosen.
    package func laterUpdated() {
        guard let panel, panel.isVisible else { return }
        let query = searchField.stringValue
        switch state {
        case .laterBead:
            break
        case .browsing where mode == .later || LaterVerb.words(in: query) != nil || (mode == .command && !query.isEmpty):
            break
        default:
            return
        }
        applyFilter(query, preservingSelection: true)
    }

    // MARK: - Activation

    private func activateSelection() {
        guard let item = results.selected else {
            if state == .timerPrompt { submitTimerField() }
            return
        }
        if let key = item.recentKey { recentUse.touch(key) }
        switch item.action {
        case .whereIs(let query, let reindex):
            beginWhereIs(query, reindex: reindex)
        case .whatsUp(let reindex):
            requestWhatsUp(force: reindex)
        case .viewWorkspace(let tag):
            finish()
            onViewWorkspace?(tag)
        case .setScreenRole(let uuid, let role):
            finish()
            onSetScreenRole?(uuid, role)
        case .later(let action, _):
            activateLater(action)
        case .startAwake(let length):
            finish()
            awake?.start(length: length)
        case .stopAwake:
            finish()
            awake?.stop()
        case .launchApp(let app):
            finish()
            appIndex.launch(app)
        case .newWindow(let app):
            openNewWindow(of: app)
        case .timer(let command):
            activateTimer(command)
        case .screenshot(let command):
            // Restore the previous window before capturing, as on Escape.
            let target = restoreTarget
            cancel()
            if case .delayed = command {
                screenshotPicker.select(restoring: target) { command.run(region: $0) }
            } else {
                command.run()
            }
        case .focusWindow(let wid, let pid):
            finish()
            onFocusWindow?(wid, pid)
        case .hint:
            break
        }
    }

    /// Another window of `app`, or its first one when it is not running.
    /// When it cannot be had, say so and give the focus back.
    private func openNewWindow(of app: AppIndex.AppEntry) {
        let target = restoreTarget
        finish()
        guard let pid = NewWindowOpener.process(of: app) else { return appIndex.launch(app) }
        Task { @MainActor [notice, appIndex] in
            let outcome = await Task.detached { NewWindowOpener.open(pid: pid) }.value
            logStderr("NEWWINDOW: \(app.bundleId ?? app.name) pid=\(pid) \(outcome)\n")
            switch outcome {
            case .asked: return
            case .noWindow: return appIndex.launch(app)
            case .noCommand: notice.show("\(app.name) has no New Window command")
            case .failed: notice.show("\(app.name) did not open a new window")
            }
            if let target { WindowFocus.focus(windowId: target.windowId, pid: target.pid) }
        }
    }

    private func activateTimer(_ command: TimerCommand) {
        switch command {
        case .prompt:
            state = .timerPrompt
            searchField.stringValue = ""
            applyModeChrome()
            applyFilter("")
            beginVoice()
        case .start(let countdown):
            finish()
            onStartTimer?(countdown.seconds, countdown.label)
        }
    }

    private func submitTimerField() {
        guard let countdown = Countdown(searchField.stringValue) else { return }
        activateTimer(.start(countdown))
    }

    // MARK: - Later (the saved-for-later inbox)

    private func activateLater(_ action: LaterAction) {
        guard let later else { return }
        switch action {
        case .save(let words):
            // The note is about the window the launcher opened over: go back to it.
            let source = laterSource
            dismissRestoringFocus()
            later.save(words: words, source: source)
        case .browse:
            switchTo(.later)
        case .openView:
            finish()
            later.openView()
        case .open(let id):
            openLaterBead(id)
        case .start(let id):
            finish()
            later.start(id)
        case .copyPrompt(let id):
            later.copyPrompt(id)
            dismissRestoringFocus()
        case .openScreenshot(let id):
            finish()
            later.openScreenshot(id)
        case .snooze(let id):
            later.snooze(id)
            backToLaterList()
        case .done(let id):
            later.done(id)
            backToLaterList()
        case .putBack(let id):
            later.putBack(id)
            backToLaterList()
        case .wake(let id):
            later.wake(id)
            backToLaterList()
        }
    }

    private func openLaterBead(_ id: BeadID) {
        let query = state == .browsing && mode == .later ? searchField.stringValue : ""
        leaveQuestion()
        mode = .later
        state = .laterBead(id, returnQuery: query)
        searchField.stringValue = ""
        applyModeChrome()
        applyFilter("")
        panel?.makeFirstResponder(searchField)
    }

    private func backToLaterList() {
        guard case .laterBead(_, let laterQuery) = state else { return }
        state = .browsing
        mode = .later
        searchField.stringValue = laterQuery
        applyModeChrome()
        applyFilter(laterQuery)
        panel?.makeFirstResponder(searchField)
    }

    // MARK: - Questions to the model ("where is …", "what's up")

    private func beginWhereIs(_ query: WhereIsQuery, reindex: Bool = false) {
        guard let panel, panel.isVisible else { return }
        let alert = NSAlert()
        guard approval.present(query, reindex: reindex, on: alert) else { return }
        stopVoice()
        removeKeyMonitor()
        alert.messageText = "Send window information to OpenAI for this search?"
        alert.informativeText = "Your question, workspace names, app names, window titles and excerpts of recognised screen text from visible and hidden workspaces — including lines and titles those windows, and windows closed today, showed earlier today — will be sent to OpenAI through your Codex CLI, and, if Codex gives no answer, to Anthropic through your Claude CLI. This authorises one search; it does not enable background monitoring."
        alert.addButton(withTitle: "Send this search")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: panel) { [weak self, weak alert] response in
            guard let self, let alert else { return }
            let choice = self.approval.resolve(alert, confirmed: response == .alertFirstButtonReturn)
            guard choice != .stale, self.panel?.isVisible == true else { return }
            self.installKeyMonitor()
            guard case .send(let search) = choice else { return }
            if search.reindex { self.reindexThen(.whereIs(search)) }
            else { self.askWhereIs(search) }
        }
    }

    private func cancelApproval() {
        guard let alert = approval.dismiss() else { return }
        if let panel, panel.attachedSheet === alert.window {
            panel.endSheet(alert.window, returnCode: .abort)
        }
    }

    private func wireQuestions() {
        askRunner.onTranscript = { [weak self] text in self?.view.appendTranscript(text) }
        askRunner.onNote = { [weak self] text in self?.view.appendTranscript("\n· \(text)\n") }
        askRunner.onFinished = { [weak self] outcome in self?.finishAsk(outcome) }
        askRunner.onRoute = { [weak self] engine, cli, arguments in
            guard let self, case .asking(let question, _, let start) = self.state else { return }
            self.state = .asking(question, engine: engine, started: start)
            self.updateHint()
            self.view.appendTranscript("→ \(engine.rawValue): \(cli) " + arguments.map(Self.shellQuoted).joined(separator: " ") + "\n\n← ")
        }
    }

    private func reindexThen(_ next: AfterIndex) {
        guard let index = screenIndex, index.isEnabled else { resume(next); return }
        beginProgress(.indexing(next, started: Date()))
        view.appendTranscript("· reading every window first…\n")
        index.reindexNow()
    }

    package func screenIndexPassEnded(forced: Bool) {
        guard panel?.isVisible == true, let next = state.passEnded(forced: forced) else { return }
        resume(next)
    }

    private func resume(_ next: AfterIndex) {
        switch next {
        case .whereIs(let query): askWhereIs(query)
        case .whatsUp(let request): showWhatsUp(refresh: request)
        }
    }

    /// Only an explicit typed or spoken request buys more time.
    /// Carry its original interval across an asynchronous index pass.
    private func requestWhatsUp(force: Bool) {
        let burst = whatsUpCache?.requestIndex()
        if force, let burst { reindexThen(.whatsUp(burst)) }
        else { showWhatsUp() }
    }

    private func showWhatsUp(refresh: MonitoringBurst? = nil) {
        guard let cache = whatsUpCache else { return }
        leaveQuestion()
        state = .summaries
        applyModeChrome()
        if let refresh { cache.refresh(after: refresh) }
        renderWhatsUp()
    }

    private func renderWhatsUp() {
        guard let cache = whatsUpCache else { return }
        let report = cache.report
        let rows = WorkspaceSummaries.results(report, lastPassEnded: screenIndex?.lastPassEnded)
        view.setBusy(report?.isRefreshing == true)
        view.showResults()
        results.replace(rows, preservingSelection: true)
    }

    package func whatsUpUpdated() {
        guard panel?.isVisible == true, state == .summaries else { return }
        renderWhatsUp()
    }

    private func askWhereIs(_ search: ApprovedQuestion) {
        let query = search.query
        let start = Date()
        guard let snapshot = snapshotProvider?() else {
            let question = WindowQuestion(query, snapshot: nil, closedWindows: [])
            beginProgress(.asking(question, engine: Ask.Engine.allCases[0], started: start))
            finishAsk(.unavailable("The brain has not sent a window snapshot yet."))
            return
        }
        let manifold = WindowQuestion.evidence(for: search, snapshot: snapshot, index: screenIndex)
        let question = WindowQuestion(query, snapshot: snapshot, closedWindows: manifold.closedWindows ?? [])
        beginProgress(.asking(question, engine: Ask.Engine.allCases[0], started: start))
        let request = WhereIs.request(for: manifold)
        let coverage = manifold.coverage
        let closedCount = manifold.closedWindows?.count ?? 0
        Self.logger.info("ask evidence: \(coverage.windows, privacy: .public) windows, \(coverage.withText, privacy: .public) with screen text, \(coverage.withEarlier, privacy: .public) with history, \(closedCount, privacy: .public) closed")
        view.appendTranscript("→ stdin (\(request.prompt.count) chars, \(coverage.windows) windows on \(coverage.workspaces) workspaces, \(coverage.withEarlier) with earlier text, \(closedCount) closed):\n\(request.prompt)\n\n")
        askRunner.start(request)
    }

    private func beginProgress(_ page: LauncherPage) {
        leaveQuestion()
        state = page
        results.replace([])
        applyModeChrome()
        view.beginTranscript()
        askTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.askTick() }
        }
    }

    private func askTick() {
        guard let start = state.started else { return }
        if Date().timeIntervalSince(start) >= Self.askDeadline {
            askRunner.cancel()
            finishAsk(.failed("no answer within \(Int(Self.askDeadline)) s; the call was stopped"))
            return
        }
        updateHint()
    }

    private func finishAsk(_ outcome: Ask.Outcome) {
        guard let start = state.started else { return }
        stopProgress()
        view.appendTranscript("\n· done in \(Int(Date().timeIntervalSince(start))) s\n")
        let page = state
        state = .answered
        switch outcome {
        case .answered(.windows(let matches, let dropped)):
            guard case .asking(let question, _, _) = page else { break }
            view.appendTranscript("\n\n✓ \(matches.count) match(es)"
                + (dropped > 0 ? ", \(dropped) id(s) not in the manifold ignored" : "") + "\n")
            view.showResults()
            results.replace(question.results(matches, snapshot: snapshotProvider?(),
                                             coverage: screenIndex?.status ?? "screen index unavailable"))
        case .answered(.workspaces):
            // Workspace summaries come through WhatsUpCache, never this runner.
            break
        case .unavailable(let why):
            view.appendTranscript("\n\n✗ unavailable: \(why)\n")
        case .failed(let why):
            view.appendTranscript("\n\n✗ failed: \(why)\n")
        case .malformed(let why):
            view.appendTranscript("\n\n✗ not the expected answer: \(why)\n")
        }
        applyModeChrome()
    }

    private func stopProgress() {
        askTicker?.invalidate()
        askTicker = nil
        view.setBusy(false)
    }

    private func leaveQuestion() {
        guard state.isQuestion || askTicker != nil else { return }
        state = .browsing
        askRunner.cancel()
        stopProgress()
        view.showResults()
    }

    private nonisolated static func shellQuoted(_ arg: String) -> String {
        if arg.isEmpty { return "''" }
        if arg.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, !arg.contains("'") { return arg }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Voice

    private func wireVoice() {
        voice.onPartial = { [weak self] text in
            guard let self else { return }
            self.showSpoken(text)
        }
        voice.onFinal = { [weak self] text in
            guard let self else { return }
            self.showSpoken(text)
            self.interpretVoice(text)
        }
        voice.onListeningChanged = { [weak self] listening in
            self?.view.updateMicButton(listening: listening)
            self?.updateHint()
        }
        voice.onError = { [weak self] msg in
            self?.view.hintLabel.stringValue = msg
        }
    }

    /// Speech replaces what is in the field, except a bang before it.
    private func showSpoken(_ text: String) {
        let bang = state == .browsing && searchField.stringValue.hasPrefix("!")
        searchField.stringValue = bang ? "!" + text : text
        applyFilter(searchField.stringValue)
    }

    @objc private func micClicked(_ sender: Any?) {
        toggleVoice()
    }

    private func toggleVoice() {
        if voice.isListening || permission == .pending(listen: true) {
            stopVoice()
            updateHint()
        } else {
            beginVoice()
        }
    }

    private func stopVoice() {
        permission.stop()
        voice.stop()
    }

    /// The system's permission prompt must appear before the pop-up panel,
    /// which would otherwise cover it.
    package func primeVoiceAuthorization() {
        guard permission.request(listen: false) == .request else { return }
        if voice.needsAuthorizationPrompt { NSApp.activate(ignoringOtherApps: true) }
        requestVoicePermission()
    }

    private func beginVoice() {
        guard !voice.isListening, panel?.isVisible == true, !approval.isOpen else { return }
        let effect = permission.request(listen: true)
        if permission == .pending(listen: true) {
            view.hintLabel.stringValue = "Requesting microphone & speech permission…"
        }
        switch effect {
        case .request: requestVoicePermission()
        case .start: voice.start()
        case .none: break
        }
    }

    private func requestVoicePermission() {
        voice.requestAuthorization { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                let listen = self.permission.resolve(granted: granted)
                guard self.panel?.isVisible == true else { return }
                self.updateHint()
                guard listen, !self.approval.isOpen else { return }
                if granted {
                    self.voice.start()
                } else {
                    self.view.micButton.isHidden = true
                    self.view.hintLabel.stringValue =
                        "Voice unavailable — grant Microphone & Speech Recognition in System Settings."
                }
            }
        }
    }

    private func interpretVoice(_ text: String) {
        guard let command = SpokenCommand(text, page: state, laterEnabled: later?.isOn == true) else { return }
        switch command {
        case .submitTimer: submitTimerField()
        case .whereIs(let query): beginWhereIs(query)
        case .whatsUp: requestWhatsUp(force: false)
        case .later(let action): activateLater(action)
        case .timer(let timer): activateTimer(timer)
        case .select: activateSelection()
        }
    }

    // MARK: - Keyboard and table delegates

    private func installKeyMonitor() {
        removeKeyMonitor()
        // AppKit calls this synchronously outside the main actor. A synchronous
        // actor-isolation check here previously crashed inside sendEvent:.
        // Read only the event and field-editor mirror, then hop to the main queue.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let key = LauncherKey(
                code: event.keyCode, command: event.modifierFlags.contains(.command),
                shift: event.modifierFlags.contains(.shift), characters: event.charactersIgnoringModifiers,
                editing: self.editorHasFocus
            ) else { return event }
            self.onMain { $0.handle(key) }
            return nil
        }
    }

    private func handle(_ key: LauncherKey) {
        guard panel?.isVisible == true, !approval.isOpen else { return }
        switch key {
        case .toggleVoice: toggleVoice()
        case .activate: activateSelection()
        case .cancel: cancel()
        case .move(let direction): results.move(direction)
        case .cycle(let forward): cycleMode(forward: forward)
        }
    }

    /// Run `body` on the main actor on the next runloop tick. Nonisolated
    /// so the non-isolated key monitor can call it; the async hop is the
    /// same one HotkeyManager / MouseDownMonitor use, and it never inserts
    /// the synchronous isolation check that crashes.
    private nonisolated func onMain(
        _ body: @escaping @MainActor (SpotlightController) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            body(self)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { results.selection.rows.count }

    package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        results.cell(in: tableView, row: row)
    }

    package func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        results.height(of: row)
    }

    package func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        results.selection.canSelect(row)
    }

    @objc private func rowDoubleClicked(_ sender: Any?) {
        activateSelection()
    }

    // MARK: - Search field keyboard handling

    package func controlTextDidChange(_ obj: Notification) {
        // A real keystroke (programmatic transcript updates don't fire this)
        // means the user chose to type — hand off from voice to keyboard so
        // partials stop overwriting what they're typing.
        stopVoice()
        switch state {
        case .browsing, .timerPrompt: break
        case .asking, .indexing, .answered, .summaries, .laterBead:
            leaveQuestion()
            state = .browsing
            applyModeChrome()
        }
        applyFilter(searchField.stringValue)
    }

    // Keep `editorHasFocus` in step with the field editor's lifecycle so
    // the non-isolated key monitor can tell "typing in the field" from
    // "the results table has first responder" without touching @MainActor
    // state (see installKeyMonitor). These fire on the main thread.
    package func controlTextDidBeginEditing(_ obj: Notification) {
        editorHasFocus = true
    }

    package func controlTextDidEndEditing(_ obj: Notification) {
        editorHasFocus = false
    }

    package func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)): handle(.move(.down))
        case #selector(NSResponder.moveUp(_:)): handle(.move(.up))
        case #selector(NSResponder.insertNewline(_:)): handle(.activate)
        case #selector(NSResponder.insertTab(_:)): handle(.cycle(forward: true))
        case #selector(NSResponder.insertBacktab(_:)): handle(.cycle(forward: false))
        case #selector(NSResponder.cancelOperation(_:)): handle(.cancel)
        default: return false
        }
        return true
    }

    package func windowDidResignKey(_ notification: Notification) {
        // System permission prompts and live dictation can transiently take focus.
        if permission == .pending(listen: true) || voice.isListening || approval.isOpen { return }
        hide()
    }
}
