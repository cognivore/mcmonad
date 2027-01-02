@testable import MCLauncher
import AppKit
@testable import MCAsk
@testable import MCWindowModel
@testable import MCLater
import MCNotice
import MCIndex
import Testing

enum LauncherInteractionChecks {
    @MainActor @Test static func launcherTakesKeysOutsideTheManagedLevels() {
        _ = NSApplication.shared
        let view = LauncherPanel(results: LauncherResults())
        let panel = view.window
        #expect(!panel.isVisible && panel.canBecomeKey && !panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.isFloatingPanel && !panel.ignoresMouseEvents)
        #expect(panel.level == .popUpMenu)
        #expect(view.searchField.window === panel)
    }

    @MainActor private final class Receiver: NSObject, PanelInput {
        var seen: [UInt16] = []
        func consume(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown else { return false }
            seen.append(event.keyCode)
            return true
        }
    }

    @MainActor @Test static func panelChromeTranscriptAndMicPreservePresentation() throws {
        _ = NSApplication.shared
        let results = LauncherResults()
        let view = LauncherPanel(results: results)

        let table = results.table
        #expect(table.headerView == nil && table.style == .plain)
        #expect(!table.allowsEmptySelection && !table.allowsMultipleSelection)
        #expect(table.selectionHighlightStyle == .regular && table.rowHeight == LauncherResults.rowHeight)
        #expect(table.tableColumns.map(\.identifier) == [NSUserInterfaceItemIdentifier("item")])

        #expect(view.micButton.image?.accessibilityDescription == "Voice")
        #expect(view.micButton.contentTintColor == .secondaryLabelColor)
        view.updateMicButton(listening: true)
        #expect(view.micButton.image?.accessibilityDescription == "Voice")
        #expect(view.micButton.contentTintColor == .systemRed)
        view.updateMicButton(listening: false)
        #expect(view.micButton.contentTintColor == .secondaryLabelColor)

        view.showHeading(for: .browsing, mode: .window)
        #expect(view.searchField.isEditable && view.searchField.isSelectable)
        #expect(view.searchField.placeholderString == LauncherPage.browsing.heading(mode: .window).placeholder)

        let resultsScroll = try #require(table.enclosingScrollView)
        let scrollViews = try #require(view.window.contentView?.subviews.compactMap { $0 as? NSScrollView })
        let transcriptScroll = try #require(scrollViews.first { $0 !== resultsScroll })
        let transcriptView = try #require(transcriptScroll.documentView as? NSTextView)
        #expect(!resultsScroll.isHidden && transcriptScroll.isHidden)

        let subviews = try #require(view.window.contentView?.subviews)
        let backdrop = try #require(subviews.first { $0.layer?.sublayers?.contains { $0 is CAShapeLayer } == true })
        let ring = try #require(backdrop.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        let ringIndex = try #require(subviews.firstIndex(of: backdrop))
        for scroll in [transcriptScroll, resultsScroll] {
            let index = try #require(subviews.firstIndex(of: scroll))
            #expect(ringIndex < index)
            #expect(backdrop.frame == scroll.frame)
        }
        #expect(ring.isHidden && ring.animationKeys() == nil)
        #expect(ring.frame.midX == backdrop.bounds.midX && ring.frame.midY == backdrop.bounds.midY)
        let path = try #require(ring.path)
        let bounds = path.boundingBoxOfPath
        #expect(abs(bounds.width - 165) < 0.1 && abs(bounds.height - 165) < 0.1)
        #expect(ring.lineCap == .round && abs(ring.lineWidth - 220 / 12) < 0.001)
        view.beginTranscript()
        view.setBusy(true)
        let turn = try #require(ring.animation(forKey: "turn") as? CABasicAnimation)
        #expect(!ring.isHidden && ring.animationKeys() == ["turn"])
        #expect(turn.duration == 1 && turn.repeatCount.isInfinite)
        #expect(turn.byValue as? Double == -2 * Double.pi)
        let end = path.currentPoint
        #expect(abs(end.x - (110 + 82.5 * cos(0.4 * .pi))) < 0.1)
        #expect(abs(end.y - (110 + 82.5 * sin(0.4 * .pi))) < 0.1)
        view.appendTranscript("sensitive excerpt\n")
        #expect(resultsScroll.isHidden && !transcriptScroll.isHidden)
        #expect(transcriptView.string == "sensitive excerpt\n")

        view.showResults()
        #expect(!resultsScroll.isHidden && transcriptScroll.isHidden)
        #expect(transcriptView.string.isEmpty)
        view.setBusy(false)
        #expect(ring.isHidden && ring.animation(forKey: "turn") == nil)
    }

    @Test static func detailsKeepOnlyRangesWithinTheUtf16Text() {
        let cup = NSRange(location: 1, length: 2)
        let end = NSRange(location: 3, length: 0)
        let text = LauncherRow.Detail("a🫖", ranges: [
            cup, end, NSRange(location: 1, length: 3), NSRange(location: NSNotFound, length: 2),
            NSRange(location: 2, length: Int.max), NSRange(location: -1, length: 1),
            NSRange(location: 0, length: -1)
        ])
        #expect(text.ranges == [cup, end])
    }

    @MainActor @Test static func resultsSelectionDynamicHeightAndHighlighting() throws {
        _ = NSApplication.shared
        let results = LauncherResults()
        let table = results.table
        #expect(table.delegate === results)
        #expect(table.dataSource === results)

        let longDetail = String(repeating: "long wrapped detail ", count: 20)
        let rows: [LauncherRow] = [
            .hint("info"),
            .timer(.prompt),
            .hint("gap"),
            .screenshot(.interactive).withDetail(
                .init(longDetail, ranges: [NSRange(location: 5, length: 7), NSRange(location: 999, length: 5)])
            ),
        ]
        results.replace(rows)
        #expect(table.numberOfRows == 4)
        #expect(table.delegate?.tableView?(table, shouldSelectRow: 0) == false)
        #expect(table.delegate?.tableView?(table, shouldSelectRow: 1) == true)
        #expect(results.canActivate(clickedRow: 1))
        #expect(!results.canActivate(clickedRow: -1))
        #expect(!results.canActivate(clickedRow: 2))
        #expect(!results.canActivate(clickedRow: 3))
        #expect(results.selected?.title == rows[1].title && !results.selectionMoved)
        results.move(.down)
        #expect(!results.canActivate(clickedRow: 1))
        #expect(results.canActivate(clickedRow: 3))
        #expect(results.selected?.title == rows[3].title && results.selectionMoved)
        results.replace(rows, preservingSelection: true)
        #expect(results.selected?.title == rows[3].title)

        #expect(results.tableView(table, heightOfRow: 1) == LauncherResults.rowHeight)
        #expect(results.tableView(table, heightOfRow: 3) > LauncherResults.rowHeight)
        #expect(results.tableView(table, heightOfRow: 99) == LauncherResults.rowHeight)

        let cell = try #require(results.tableView(table, viewFor: nil, row: 3) as? NSTableCellView)
        #expect(cell.imageView?.image != nil)
        let rendered = try #require(cell.textField?.attributedStringValue)
        let detailStart = (rows[3].title as NSString).length + 1
        #expect(rendered.attribute(.foregroundColor, at: detailStart, effectiveRange: nil) as? NSColor == .secondaryLabelColor)
        #expect(rendered.attribute(.foregroundColor, at: detailStart + 5, effectiveRange: nil) as? NSColor == .systemOrange)
        #expect(results.tableView(table, viewFor: nil, row: 99) == nil)
        results.replace([.hint("empty")], preservingSelection: true)
        #expect(results.selected == nil)
        #expect(!results.canActivate(clickedRow: 0))
        #expect(!results.canActivate(clickedRow: 3))
    }

    @MainActor @Test static func closingResultsReleasesTheIconSnapshot() throws {
        let results = LauncherResults()
        let table = results.table
        func firstImage() throws -> NSImage {
            let cell = try #require(results.tableView(table, viewFor: nil, row: 0) as? NSTableCellView)
            return try #require(cell.imageView?.image)
        }

        let rows: [LauncherRow] = [.timer(.prompt)]
        results.replace(rows)
        let before = try firstImage()
        results.replace(rows)
        let reused = try firstImage()
        #expect(before === reused)
        results.replace([])
        results.replace(rows)
        let fresh = try firstImage()
        #expect(before !== fresh)
        #expect(fresh.size == NSSize(width: 22, height: 22))
    }

    @MainActor @Test static func everyActionSuppliesAnIcon() throws {
        let app = AppIndex.AppEntry(name: "Acorn", url: URL(fileURLWithPath: "/Acorn.app"),
                                    bundleId: "test.acorn", haystack: "acorn")
        let query = try #require(WhereIsQuery("where is draft"))
        let window = OverlayWindowEntry(windowId: 7, pid: 42, appName: "Notes", title: "Draft", bundleId: nil,
                                        workspaceTag: "A", frame: .zero, isFocused: true, isFloating: false)
        #expect(LauncherRow(title: "a", action: .launchApp(app)).icon == .file("/Acorn.app"))
        #expect(LauncherRow(title: "a", action: .newWindow(app)).icon == .file("/Acorn.app"))
        #expect(LauncherRow.window((window: window, tag: "A")).icon == .app(42))
        #expect(LauncherRow.timer(.prompt).icon == .symbol("timer"))
        #expect(LauncherRow.screenshot(.interactive).icon == .symbol("camera"))
        #expect(LauncherRow(title: "q", action: .whereIs(query, reindex: false)).icon == .symbol("sparkles"))
        #expect(LauncherRow.whatsUp(enabled: false).icon == .symbol("sparkles"))
        #expect(LauncherRow(title: "w", action: .viewWorkspace(tag: "A")).icon == .symbol("rectangle.3.group"))
        #expect(LauncherRow(title: "s", action: .setScreenRole(uuid: "u", role: .secondary)).icon == .symbol("display.2"))
        #expect(LauncherRow(title: "l", action: .later(.browse, symbol: "tray")).icon == .symbol("tray"))
        #expect(LauncherRow(title: "k", action: .startAwake(length: "30")).icon == .symbol("cup.and.saucer"))
        #expect(LauncherRow(title: "k", action: .stopAwake).icon == .symbol("cup.and.saucer"))
        #expect(LauncherRow.hint("h").icon == .symbol("info.circle"))
    }

    @MainActor @Test static func uiTimerStopsWhenItsOwnerGoesAway() throws {
        var owner: Receiver? = Receiver()
        weak var weakOwner: Receiver?
        weakOwner = owner
        let tick = Timer.repeating(for: try #require(owner), every: 60) { $0.seen.append(1) }
        defer { tick.invalidate() }
        tick.fire()
        #expect(tick.isValid && owner?.seen == [1])
        owner = nil
        #expect(weakOwner == nil)
        tick.fire()
        #expect(!tick.isValid)
    }

    @MainActor @Test static func onlyTheReceivingPanelSeesAKey() throws {
        _ = NSApplication.shared
        let first = LauncherPanel(results: LauncherResults()).window
        let second = LauncherPanel(results: LauncherResults()).window
        let a = Receiver(), b = Receiver()
        first.delegate = a
        second.delegate = b
        for (window, code) in [(first, UInt16(48)), (second, UInt16(53))] {
            let press = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "",
                                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
            window.sendEvent(try #require(press))
        }
        #expect(a.seen == [48])
        #expect(b.seen == [53])
    }

    @Test static func editorOwnsNavigation() {
        func key(_ code: UInt16, editing: Bool, shift: Bool = false) -> LauncherKey? {
            LauncherKey(code: code, command: false, shift: shift, characters: nil, editing: editing)
        }
        let navigation: [(UInt16, LauncherKey)] = [
            (36, .activate), (76, .activate), (53, .cancel), (125, .move(.down)),
            (126, .move(.up)), (48, .cycle(forward: true)),
        ]
        for (code, action) in navigation {
            #expect(key(code, editing: false) == action)
            #expect(key(code, editing: true) == nil)
        }
        #expect(key(48, editing: false, shift: true) == .cycle(forward: false))
        #expect(key(0, editing: false) == nil)
        for editing in [false, true] {
            let shortcut = LauncherKey(code: 37, command: true, shift: false, characters: "L", editing: editing)
            #expect(shortcut == .toggleVoice)
        }
    }

    @Test static func permissionCanOutliveTheField() {
        for prime in [false, true] {
            for stop in [false, true] {
                var permission = VoicePermission.idle
                if prime {
                    let startup = permission.request(listen: false)
                    #expect(startup && !permission.isWaiting)
                }
                let first = permission.request(listen: true)
                #expect(first == !prime)
                let second = permission.request(listen: true)
                #expect(!second && permission.isWaiting)
                if stop { permission.stop() }
                let wantsAudio = permission.resolve()
                #expect(wantsAudio == !stop)
                #expect(permission == .idle)
                let duplicate = permission.resolve()
                #expect(!duplicate)
                let reopen = permission.request(listen: true)
                #expect(reopen, "A new search must recheck the system permissions.")
            }
        }
        var pending = VoicePermission.idle
        _ = pending.request(listen: false)
        let wantsAudio = pending.resolve()
        #expect(!wantsAudio)
        _ = pending.request(listen: true)
        let prime = pending.request(listen: false)
        #expect(!prime && pending.isWaiting)
        pending.stop()
        let resumed = pending.request(listen: true)
        #expect(!resumed && pending.isWaiting)
    }

    @Test static func approvalBelongsToExactlyOneSheetAndQuery() throws {
        let first = try #require(WhereIsQuery("where is invoice"))
        let second = try #require(WhereIsQuery("where is draft"))
        let old = NSObject()
        let new = NSObject()
        for reindex in [false, true] {
            var approval = QuestionApproval<NSObject>()
            let started = approval.present(first, reindex: !reindex, on: old)
            let overlap = approval.present(second, reindex: reindex, on: new)
            #expect(started && !overlap && approval.isOpen)
            // The menu replaces the search while the first sheet is visible.
            let ended = approval.dismiss()
            #expect(ended === old)
            #expect(!approval.isOpen)
            let replacement = approval.present(second, reindex: reindex, on: new)
            #expect(replacement)
            let late = approval.resolve(old, confirmed: true)
            #expect(late == .stale)
            #expect(approval.isOpen)
            guard case .send(let search) = approval.resolve(new, confirmed: true) else {
                Issue.record("The current sheet should authorise its own search")
                return
            }
            #expect(search.query == second)
            #expect(search.reindex == reindex)
            let duplicate = approval.resolve(new, confirmed: true)
            #expect(duplicate == .stale)
            #expect(!approval.isOpen)
        }
        var approval = QuestionApproval<NSObject>()
        _ = approval.present(first, reindex: false, on: old)
        let cancelled = approval.resolve(old, confirmed: false)
        let late = approval.resolve(old, confirmed: true)
        #expect(cancelled == .cancelled)
        #expect(late == .stale)
        #expect(!approval.isOpen)
    }

    @Test static func forcedRefreshResumesOnce() throws {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let query = try #require(WhereIsQuery("where is the invoice"))
        let sheet = NSObject()
        var approval = QuestionApproval<NSObject>()
        _ = approval.present(query, reindex: true, on: sheet)
        guard case .send(let search) = approval.resolve(sheet, confirmed: true) else {
            Issue.record("A forced cloud search needs one approval before it can read the windows")
            return
        }
        for next in [AfterIndex.whereIs(search), .whatsUp(MonitoringBurst(now: { .now }))] {
            var page = LauncherPage.progress(.indexing(next), started: now)
            let ordinary = page.passEnded(forced: false)
            #expect(ordinary == nil)
            #expect(page == .progress(.indexing(next), started: now))
            let forced = page.passEnded(forced: true)
            #expect(forced == next)
            #expect(page == .browsing)
            let duplicate = page.passEnded(forced: true)
            #expect(duplicate == nil)
        }
        let question = WindowQuestion(query, snapshot: nil, closedWindows: [])
        let replaced: [LauncherPage] = [.browsing, .timerPrompt, .answered, .summaries,
                                        .progress(.asking(question, engine: .claude), started: now)]
        for replacement in replaced {
            var page = replacement
            let resumed = page.passEnded(forced: true)
            #expect(resumed == nil)
            #expect(page == replacement)
        }
    }

    @MainActor @Test static func approvedQuestionUsesOneHistoryUntilIndexingStops() throws {
        let query = try #require(WhereIsQuery("where is Draft"))
        var approval = QuestionApproval<NSObject>()
        let sheet = NSObject()
        _ = approval.present(query, reindex: false, on: sheet)
        guard case .send(let search) = approval.resolve(sheet, confirmed: true) else {
            Issue.record("The approved question should have been ready for the history lookup.")
            return
        }

        func snapshot(_ entries: [(UInt32, String)]) -> OverlaySnapshot {
            let windows = entries.map { id, title in
                OverlayWindowEntry(windowId: id, pid: 20, appName: "Notes", title: title, bundleId: nil,
                                   workspaceTag: "A", frame: .zero, isFocused: id == 7, isFloating: false)
            }
            let screen = OverlayScreenEntry(screenId: 1, frame: .zero, workspaceTag: "A", isActive: true, windows: windows)
            return OverlaySnapshot(debugOverlays: false, screens: [screen], hiddenWorkspaces: [], ignoredWindows: [])
        }
        let current = snapshot([(7, "Final")])
        let index = ScreenIndex(executableReplaced: { true })
        index.setEnabled(true)
        defer { index.setEnabled(false) }
        index.noteSnapshot(snapshot([(5, "Draft closed"), (7, "Draft renamed")]))
        index.noteSnapshot(current)
        let before = WindowQuestion.evidence(for: search, snapshot: current, index: index)
        index.setEnabled(false)
        let after = WindowQuestion.evidence(for: search, snapshot: current, index: index)
        #expect(before.closedIds == [5])
        #expect(before.closedWindows?.first?.workspace == "A")
        #expect(before.workspaces.first?.windows.first?.earlier?.contains { $0.hasSuffix("title: Draft renamed") } == true)
        #expect(after == WindowQuestion.evidence(for: search, snapshot: current, index: nil))
        #expect(after.windowIds == [7] && after.closedWindows == nil)
        #expect(!Ask.prompt(for: after).contains("Draft closed"))
        #expect(!Ask.prompt(for: after).contains("Draft renamed"))
    }

    @MainActor @Test static func answerResolvesAgainstCurrentWindows() throws {
        let query = try #require(WhereIsQuery("where is Draft"))
        let closed = Ask.ManifoldClosedWindow(id: 5, app: "Notes", title: "Draft", workspace: "C",
                                              closedAt: "14:07", earlier: ["Synthetic previous text"])
        func snapshot(_ pids: [Int32], tag: String = "A", title: String = "Draft") -> OverlaySnapshot {
            let windows = pids.map {
                OverlayWindowEntry(windowId: 7, pid: $0, appName: "Notes", title: title, bundleId: nil,
                                   workspaceTag: nil, frame: .zero, isFocused: true, isFloating: false)
            }
            let screen = OverlayScreenEntry(screenId: 1, frame: .zero, workspaceTag: tag, isActive: true, windows: windows)
            return OverlaySnapshot(debugOverlays: false, screens: [screen], hiddenWorkspaces: [], ignoredWindows: [])
        }
        let question = WindowQuestion(query, snapshot: snapshot([20]), closedWindows: [closed])
        let gone = WhereIs.Match(windowId: 5, reason: "Saw Draft")
        let found = WhereIs.Match(windowId: 7, reason: "Draft")
        let rows = question.results([gone, found], snapshot: snapshot([20], tag: "B", title: "Final"), coverage: "")
        try #require(rows.count == 2)
        #expect(!rows[0].activatable)
        #expect(rows[0].title == "Notes — Draft   ·  closed 14:07 (was on C)")
        #expect(rows[0].detail?.ranges == [NSRange(location: 4, length: 5)])
        #expect(rows[1].title == "Notes — Final   ·  B")
        guard case .focusWindow(7, 20) = rows[1].action else {
            Issue.record("Only the original window owner should receive focus")
            return
        }
        // Discard unknown and ambiguous identities without reordering valid matches.
        let unknown = WhereIs.Match(windowId: 99, reason: "Unknown")
        let mixed = question.results([unknown, found, gone], snapshot: snapshot([20]), coverage: "")
        #expect(mixed.map(\.title) == ["Notes — Draft   ·  A", rows[0].title])
        #expect(mixed.first?.detail?.ranges == [NSRange(location: 0, length: 5)])
        let noMatch = "No match for “Draft”. Screen evidence: test."
        for pids: [Int32] in [[], [21], [20, 20], [20, 21], [21, 20]] {
            let current = snapshot(pids)
            let stale = question.results([found], snapshot: current, coverage: "test")
            #expect(stale.map(\.title) == [noMatch])
            #expect(stale.allSatisfy { !$0.activatable })
            let other = WindowQuestion(query, snapshot: current, closedWindows: [])
            let late = other.results([found], snapshot: snapshot([20]), coverage: "test")
            #expect(late.map(\.title) == [noMatch])
            #expect(late.allSatisfy { !$0.activatable })
        }
        let ambiguous = WindowQuestion(query, snapshot: snapshot([20]), closedWindows: [closed, closed])
        let repeated = ambiguous.results([gone, found], snapshot: snapshot([20]), coverage: "")
        #expect(repeated.map(\.title) == ["Notes — Draft   ·  A"])
        let empty = question.results([], snapshot: nil, coverage: "index off")
        #expect(empty.map(\.title) == ["No match for “Draft”. Screen evidence: index off."])
    }

    @MainActor @Test static func monitoringCommandsAndReport() {
        let spoken = LauncherQuery("!what's up", summariesEnabled: true, input: .speech).builtin
        #expect(spoken?.recentKey == nil)
        guard case .whatsUp(false)? = spoken?.action,
              case .whereIs(_, false)? = LauncherQuery("!where is draft", summariesEnabled: true, input: .speech).builtin?.action,
              case .whatsUp(false)? = LauncherQuery("what's up", summariesEnabled: true).builtin?.action,
              case .whatsUp(true)? = LauncherQuery("!sup", summariesEnabled: true).builtin?.action else {
            Issue.record("Only an explicit bang requests a fresh screen pass")
            return
        }
        #expect(LauncherPage.summaries.transcript("what's up", field: "") == nil)
        let disabled = WorkspaceSummaries.results(nil, lastPassEnded: nil)
        #expect(disabled.count == 2)
        #expect(disabled.allSatisfy { !$0.activatable })
        let report = WhatsUpCache.Report(minutes: 60, summariesAsOf: nil, rows: [], isRefreshing: false)
        let enabled = WorkspaceSummaries.results(report, lastPassEnded: nil)
        #expect(enabled.first?.title.contains("60 min left") == true)
    }

    @MainActor @Test static func laterRowsAndSpeech() throws {
        let json = """
        {"protocol":1,"readAt":0,"unreadable":[],"beads":[
            {"id":"b1","title":"Stargaze","status":"open","standing":"ready","priority":1,
             "createdAt":0,"labels":[],"waitsFor":[],"actions":["start","done","unknown"]}]}
        """
        let snapshot = try JSONDecoder().decode(LaterSnapshot.self, from: Data(json.utf8))
        let id = try JSONDecoder().decode(BeadID.self, from: Data(#""b1""#.utf8))
        let inbox = LauncherInbox(snapshot: snapshot, problem: nil, source: nil, now: Date(timeIntervalSinceReferenceDate: 20))
        let recent = RecentUse()
        let search = LauncherQuery("Stargaze", summariesEnabled: false)
        let results = inbox.list(search, recent: recent)
        #expect(results.count == 2)
        guard case .later(.open(id), _)? = results.first?.action,
              case .later(.save("Stargaze"), _)? = results.last?.action else {
            Issue.record("The matching bead must precede the option to save the search as a note")
            return
        }
        let specific = LauncherQuery("later Stargaze", summariesEnabled: false)
        #expect(inbox.commands(specific).count == 1)
        #expect(inbox.list(specific, recent: recent).isEmpty)
        let actions = inbox.actions(id) { _ in false }
        #expect(actions.count == 3)
        #expect(actions.first?.activatable == false)
        #expect(actions.first?.detail?.text.contains("b1 · P1 · ready") == true)
        let missing = try JSONDecoder().decode(BeadID.self, from: Data(#""missing""#.utf8))
        #expect(inbox.actions(missing) { _ in false }.map(\.title) == [LauncherInbox.missingBeadHint])
        let page = LauncherPage.laterBead(id, returning: .init(.later, "Stargaze"))
        #expect(page.transcript("done", field: "") == nil)
        #expect(LauncherPage.answered.transcript("timer 5", field: "") == nil)
        for fragment in [" \t", "!", " !  ", "!!", "!?!"] {
            #expect(LauncherPage.browsing.transcript(fragment, field: "draft") == nil)
        }
        #expect(LauncherPage.browsing.transcript("Terminal", field: "!Ter") == "!Terminal")
        #expect(LauncherPage.browsing.transcript("!Terminal", field: "!Ter") == "!Terminal")
        #expect(LauncherPage.timerPrompt.transcript("5", field: "!") == "5")

        let window = LaterSource(window: .mac(windowId: 99, pid: 12), app: "Notes", title: "Test", workspace: nil)
        let overWindow = LauncherInbox(snapshot: snapshot, problem: nil, source: window, now: inbox.now)
        func speech(_ text: String) -> LauncherQuery { LauncherQuery(text, summariesEnabled: false, input: .speech) }
        let typed = overWindow.commands(LauncherQuery("later", summariesEnabled: false))
        let spoken = overWindow.commands(speech("to do"))
        #expect(typed.count == 2 && spoken.count == 1)
        #expect(speech("later Stargaze").suggestions(in: nil).isEmpty)
        guard case .later(.save(""), _)? = typed.first?.action,
              case .later(.browse, _)? = spoken.first?.action,
              case .later(.save("Stargaze"), _)? = speech("later Stargaze").suggestions(in: inbox).first?.action,
              case .timer(.start(let timer))? = speech("timer five").builtin?.action else {
            Issue.record("Only an explicit request may save the foreground window")
            return
        }
        #expect(timer.minutes == 5)
        #expect(speech("timer").builtin?.recentKey == nil)

        // A refreshed inbox should update a window-mode browse without turning
        // spoken input into permission to save the focused window.
        let empty = LauncherInbox(snapshot: nil, problem: nil, source: window, now: inbox.now)
        func refresh(_ text: String, input: LauncherQuery.Input) throws -> LauncherQuery {
            try #require(LauncherQuery.filter(.init(.window, text, input: input), after: .later,
                                              summariesEnabled: false, selectionMoved: true))
        }
        let browse = try refresh(" !  To do, ", input: .speech)
        let save = try refresh(" ! later", input: .field)
        guard case .later(.browse, _)? = browse.suggestions(in: overWindow).first?.action,
              case .later(.save(""), _)? = save.suggestions(in: overWindow).first?.action else {
            Issue.record("A prefixed inbox refresh must preserve the original input authority")
            return
        }
        #expect(browse.suggestions(in: empty).first?.title != browse.suggestions(in: overWindow).first?.title)
        let note = try refresh(" ! later  Save Draft", input: .speech)
        #expect(overWindow.list(note, recent: recent).isEmpty)
        guard case .later(.save("Save Draft"), _)? = note.suggestions(in: overWindow).first?.action else {
            Issue.record("The note should appear once with its original case")
            return
        }

        // The new-window shortcut modifies the text but does not type it for us.
        let spokenLater = LauncherPage.Search(.command, "later", input: .speech)
        let next = try #require(LauncherPage.browsing.toggle("new-window", current: spokenLater))
        let prefixed = LauncherQuery(next.query, summariesEnabled: false, input: next.input)
        guard case .later(.browse, _)? = prefixed.suggestions(in: overWindow).first?.action else {
            Issue.record("Adding a bang to spoken Later must not offer to save the foreground window")
            return
        }
    }

    @Test static func toggleAndModeSequencing() throws {
        let off = LauncherMode.available(laterEnabled: false)
        let on = LauncherMode.available(laterEnabled: true)
        #expect(off == [.command, .window])
        #expect(on == [.command, .window, .later])
        #expect(LauncherPage.Search(.later).resolved(in: off).mode == .command)
        #expect(LauncherPage.Search(.later).resolved(in: on).mode == .later)
        let spoken = LauncherPage.Search(.later, "!later", input: .speech)
        #expect(spoken.resolved(in: off) == .init(.command, "!later", input: .speech))
        #expect(LauncherMode.window.step(forward: true, among: off) == .command)
        #expect(LauncherMode.command.step(forward: false, among: off) == .window)
        #expect(LauncherMode.command.step(forward: false, among: on) == .later)
        #expect(LauncherMode.later.step(forward: true, among: on) == .command)

        let browsing = LauncherPage.browsing
        #expect(browsing.toggle("command", current: nil) == .init(.command))
        #expect(browsing.toggle("window", current: nil) == .init(.window))
        #expect(browsing.toggle("later", current: nil) == .init(.later))
        #expect(browsing.toggle("new-window", current: nil) == .init(.command, "!"))

        #expect(browsing.toggle("command", current: .init(.command, "chr")) == nil)
        #expect(browsing.toggle("window", current: .init(.command, "chr")) == .init(.window))
        #expect(browsing.toggle("new-window", current: .init(.command, "chr")) == .init(.command, "!chr"))
        #expect(browsing.toggle("new-window", current: .init(.command, "!chr")) == nil)
        #expect(browsing.toggle("new-window", current: .init(.window, "chr")) == .init(.command, "!"))

        let id = try JSONDecoder().decode(BeadID.self, from: Data(#""b1""#.utf8))
        let subpages: [LauncherPage] = [.timerPrompt, .answered, .summaries, .laterBead(id, returning: .init(.later, "q"))]
        for page in subpages {
            #expect(page.toggle("window", current: .init(.command, "x")) == nil)
            #expect(page.toggle("new-window", current: .init(.command, "x")) == .init(.command, "!"))
        }
    }

    @MainActor @Test static func shortcutsAndTabPresentTheSameModes() throws {
        _ = NSApplication.shared
        let view = LauncherPanel(results: LauncherResults())
        for enabled in [false, true] {
            let modes = LauncherMode.available(laterEnabled: enabled)
            let shortcuts: [(String, LauncherMode, String)] = [
                (#"{"cmd":"show-window-picker"}"#, .window, ""),
                (#"{"cmd":"show-spotlight"}"#, .command, ""),
                (#"{"cmd":"show-spotlight","mode":"command"}"#, .command, ""),
                (#"{"cmd":"show-spotlight","mode":"window"}"#, .window, ""),
                (#"{"cmd":"show-spotlight","mode":"new-window"}"#, .command, "!"),
                (#"{"cmd":"show-spotlight","mode":"later"}"#, enabled ? .later : .command, ""),
                (#"{"cmd":"show-spotlight","mode":"unknown"}"#, .command, "")
            ]
            for (wire, expected, query) in shortcuts {
                let command = try JSONDecoder().decode(IPCCommand.self, from: Data(wire.utf8))
                guard case .desktop(.showSpotlight(let name)) = command else {
                    Issue.record("The desktop should deliver a launcher shortcut")
                    return
                }
                let request = try #require(LauncherPage.browsing.toggle(name, current: nil))
                let page = request.resolved(in: modes)
                #expect(page.query == query && page.input == .field)
                view.showHeading(for: .browsing, mode: page.mode)
                #expect(view.searchField.placeholderString == expected.heading.placeholder)
                let next = page.mode.step(forward: true, among: modes)
                #expect(next.step(forward: false, among: modes) == expected)
            }
        }
        let malformed = Data(#"{"cmd":"show-spotlight","mode":7}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(IPCCommand.self, from: malformed) }
        #expect(!view.window.isVisible)
    }

    @MainActor @Test static func navigationKeepsTheOriginOfAQuestion() throws {
        let id = try JSONDecoder().decode(BeadID.self, from: Data(#""b1""#.utf8))
        for input in [LauncherQuery.Input.field, .speech] {
            for text in ["what's up", "where is draft"] {
                let question = LauncherPage.Search(.command, text, input: input)
                let prefixed = try #require(LauncherPage.browsing.toggle("new-window", current: question))
                let saved = LauncherPage.Search(.later, "!" + text, input: input)
                let details = LauncherPage.laterBead(id, returning: saved)
                let restored = try #require(details.parent(in: .later)?.replacement)
                let fallback = restored.resolved(in: LauncherMode.available(laterEnabled: false))
                for search in [prefixed, restored, fallback] {
                    let query = try #require(LauncherQuery.filter(search, after: .later, summariesEnabled: true,
                                                                   selectionMoved: true))
                    guard let action = query.builtin?.action else {
                        Issue.record("The original question should still be selectable")
                        return
                    }
                    switch action {
                    case .whereIs(_, let fresh), .whatsUp(let fresh):
                        #expect(fresh == (input == .field))
                    default: Issue.record("The restored text no longer asks a question")
                    }
                }
            }
        }
    }

    @Test static func pageEscapeTypingAndQuestionLifecycle() throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let query = try #require(WhereIsQuery("where is invoice"))
        let question = WindowQuestion(query, snapshot: nil, closedWindows: [])
        let id = try JSONDecoder().decode(BeadID.self, from: Data(#""b1""#.utf8))
        let refresh = AfterIndex.whatsUp(MonitoringBurst(now: { .now }))
        let indexing = LauncherPage.progress(.indexing(refresh), started: t0)
        let asking = LauncherPage.progress(.asking(question), started: t0)
        #expect(asking == .progress(.asking(question, engine: .codex), started: t0))

        for mode in LauncherMode.allCases {
            #expect(LauncherPage.browsing.parent(in: mode) == nil)
            let timer = try #require(LauncherPage.timerPrompt.parent(in: mode))
            #expect(timer.replacement == .init(mode) && !timer.refocus)
            for qPage in [indexing, asking, .answered, .summaries] {
                let back = try #require(qPage.parent(in: mode))
                #expect(back.replacement == nil && back.refocus)
                #expect(!qPage.acceptsTyping)
            }
        }
        let saved = LauncherPage.Search(.later, "Stargaze", input: .speech)
        let details = try #require(LauncherPage.laterBead(id, returning: saved).parent(in: .later))
        #expect(details.replacement == saved && details.refocus)
        #expect(!LauncherPage.laterBead(id, returning: .init(.later)).acceptsTyping)
        #expect(LauncherPage.browsing.acceptsTyping && LauncherPage.timerPrompt.acceptsTyping)

        // Route switches preserve elapsed time. Only the runner can time a question out.
        var active = asking
        #expect(!active.indexTimedOut(at: t0.addingTimeInterval(121), deadline: 120))
        let routed = active.route(to: .claude)
        #expect(routed)
        #expect(active == .progress(.asking(question, engine: .claude), started: t0))
        let routedHint = active.hint(mode: .command, availableModes: [.command, .window],
                                     voiceDenied: true, listening: false, screenDenied: false,
                                     now: t0.addingTimeInterval(12))
        #expect(routedHint.contains(Ask.Engine.claude.model) && routedHint.contains("12 s"))
        let completion = active.finish(at: t0.addingTimeInterval(15))
        let done = try #require(completion)
        #expect(done.question == question && done.elapsed == 15)
        #expect(active == .answered)
        let stale = active.finish(at: t0.addingTimeInterval(16))
        let rerouted = active.route(to: .codex)
        #expect(stale == nil && !rerouted)

        // Forced indexing ignores route updates and retires cleanly on timeout.
        var reindexing = indexing
        let didSwitch = reindexing.route(to: .claude)
        #expect(!didSwitch)
        #expect(!reindexing.indexTimedOut(at: t0.addingTimeInterval(119), deadline: 120))
        #expect(reindexing.indexTimedOut(at: t0.addingTimeInterval(120), deadline: 120))
        let timeout = reindexing.finish(at: t0.addingTimeInterval(120))
        let timedOut = try #require(timeout)
        #expect(timedOut.question == nil && timedOut.elapsed == 120)
        #expect(reindexing == .answered)
        let lateEnd = reindexing.passEnded(forced: true)
        #expect(lateEnd == nil)

        // Permission waiting flag tracks only an active audio request.
        var permission = VoicePermission.idle
        #expect(!permission.isWaiting)
        _ = permission.request(listen: false)
        #expect(!permission.isWaiting)
        _ = permission.request(listen: true)
        #expect(permission.isWaiting)
        permission.stop()
        #expect(!permission.isWaiting)
    }
}
