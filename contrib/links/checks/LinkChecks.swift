@testable import MCLinkWire
@testable import MCLinks
import MCWindowModel
import Testing
import Foundation

enum LinkChecks {
    @Test static func webLinks() throws {
        // Web links only, as they came.
        precondition(WebLink("https://example.org/a?b=c#d")?.url.absoluteString == "https://example.org/a?b=c#d")
        precondition(WebLink("HTTP://example.org") != nil)
        for bad in ["", "example.org", "file:///etc/passwd", "javascript:alert(1)", "https://", "-a",
                    "https://example.org/" + String(repeating: "x", count: WebLink.maxLength)] {
            precondition(WebLink(bad) == nil, "accepted \(bad.prefix(40))")
        }

        // open ← zsh ← claude ← zsh ← login ← terminal ← launchd.
        let parents: [pid_t: pid_t] = [90: 80, 80: 70, 70: 60, 60: 1]
        precondition(ancestry(of: 90) { parents[$0] } == [90, 80, 70, 60])
        precondition(ancestry(of: 5) { parents[$0] } == [])
        precondition(ancestry(of: 2) { [2: 3, 3: 2][$0] } == [2, 3])
        precondition(ancestry(of: getpid()).starts(with: [getpid(), getppid()]))

        // The line both ends agree on.
        let request = OpenLinkRequest(link: WebLink("https://example.org/")!, senderPids: [90, 80])
        let line = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(OpenLinkRequest.self, from: line)
        precondition(decoded == request)
        precondition(!line.contains(0x0A))

        func notice(_ from: String?, _ to: String?) -> String {
            linkNoticeText(site: WebLink("https://example.com/blah?example=boop")!.url.host!,
                           from: from, to: to, browser: "LibreWolf")
        }
        precondition(notice("w", "n") == "example.com (w) -> n")
        precondition(notice(nil, "n") == "example.com -> n")
        precondition(notice("w", nil) == "example.com (w) -> LibreWolf")
        #expect(placementText(sender: "codex", from: "w", to: "o8") == "codex (w) -> o8")
        #expect(placementText(sender: "codex", from: nil, to: "o8") == "codex -> o8")
    }

    @Test static func quietLinksOnlyHideTheirOwnFocusEchoes() {
        let now = ContinuousClock.now
        var echo = DeliveryEcho(browser: 7, expiry: nil)
        func unexpectedRead() -> pid_t? {
            Issue.record("Only a recent focus report from the browser needs the frontmost app.")
            return nil
        }
        #expect(echo.matches(7, at: now, frontmost: unexpectedRead))
        #expect(!echo.matches(3, at: now, frontmost: unexpectedRead))
        echo.expiry = now + .seconds(2)
        #expect(echo.matches(7, at: now, frontmost: { 3 }))
        #expect(!echo.matches(7, at: now, frontmost: { 7 }))
        #expect(!echo.matches(3, at: now, frontmost: unexpectedRead))
        #expect(echo.matches(7, at: now + .milliseconds(1999), frontmost: { 3 }))
        #expect(!echo.matches(7, at: now + .seconds(2), frontmost: unexpectedRead))
    }

    @MainActor @Test static func handoffPollingStopsAtTheFirstClearObservation() async {
        for limit in [60, 100, 300] {
            for blocked in [0, 1, limit - 1, limit, limit + 1] {
                var reads = 0
                await LinkRouter.wait(limit, every: 0) {
                    reads += 1
                    return reads <= blocked
                }
                #expect(reads == min(limit, blocked + 1))
            }
        }
    }

    @MainActor @Test static func browserFocusWaitsForTheRequestedWindow() async throws {
        let target = try #require(WindowTarget(observed: (41, 12)))
        let reused = try #require(WindowTarget(observed: (41, 22)))
        func router() -> LinkRouter {
            LinkRouter { _ in Issue.record("Choosing a local browser window sent an unexpected request.") }
        }
        for quiet in [false, true] {
            let absent = await router().focusForDelivery(
                nil, quiet: quiet,
                focus: { _ in Issue.record("No target to focus.") },
                front: { Issue.record("No target to inspect."); return nil },
                makeMain: { _ in Issue.record("No browser to update."); return false },
                wait: { _ in Issue.record("No target to wait for.") }
            )
            #expect(!absent)

            // Confirm at every poll and once beyond the budget. The browser
            // gets 150 ms to follow a foreground change that the brain began.
            let grace = quiet ? 0 : 15
            let limit = grace + 60
            for confirmation in 0...limit {
                var reads = 0
                var requests: [Int] = []
                var waits: [UInt64] = []
                let picked = await router().focusForDelivery(target, quiet: quiet, focus: {
                    #expect($0 == target)
                    requests.append(reads)
                }, front: {
                    reads += 1
                    // A reused number does not make another app's window ours.
                    return reads < confirmation ? reused : target
                }, makeMain: {
                    #expect($0 == target && reads >= confirmation)
                    return reads > confirmation
                }, wait: { waits.append($0) })

                let requested = confirmation >= grace
                let confirmed = confirmation < limit
                #expect(picked == confirmed)
                #expect(reads == min(confirmation + 1, limit))
                #expect(requests == (requested ? [grace] : []))
                var expected = Array<UInt64>(repeating: 10_000_000, count: confirmation)
                if requested && confirmed { expected.append(120_000_000) }
                #expect(waits == expected)
            }
        }
    }
}
