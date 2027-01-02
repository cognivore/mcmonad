@testable import MCWindowModel
@testable import MCWindowServer
import Foundation
import Testing

enum WindowChecks {
    @Test static func resizeOnTheDestinationDisplay() throws {
        // A full-width terminal returning from a parked corner must shrink
        // before its right edge reaches the shorter neighboring display.
        let screen = CGRect(x: -3440, y: 0, width: 3440, height: 1440)
        let neighbor = CGRect(x: 0, y: 0, width: 1728, height: 1085)
        let target = CGRect(x: -2290, y: 0, width: 2290, height: 1440)
        let origin = try #require(stagingOrigin(
            target: target, current: screen.size, screen: screen, others: [neighbor]
        ))
        #expect(origin == screen.origin)
        #expect(screen.contains(CGRect(origin: origin, size: target.size)))
        #expect(stagingOrigin(target: target, current: target.size, screen: screen, others: [neighbor]) == nil)
        #expect(stagingOrigin(target: target, current: screen.size, screen: screen, others: []) == nil)
    }

    @Test @MainActor static func focusRepliesEchoTheExactRequest() async throws {
        struct Message: Decodable, Equatable {
            let event: String
            let id: UInt64?
            let windowId: UInt32?
            let pid: Int32?
        }

        let server = SocketServer()
        let peer = try SocketPeer(server)
        typealias Focus = (windowId: UInt32, pid: Int32)
        let cases: [(UInt64, Focus?, Focus?)] = [
            (9_007_199_254_740_993, (7, 42), (7, 42)),
            (.max, nil, nil),
            (1, (0, 42), nil),
            (2, (7, 0), nil),
            (3, (7, -1), nil),
            (.max - 1, (.max, .max), (.max, .max)),
        ]
        let unsolicited = try #require(WindowTarget(observed: (8, 9)))
        for (id, observation, expected) in cases {
            server.onCommand = { [weak server] command in
                guard case .queryFocusedWindow(let request) = command else {
                    Issue.record("Expected a focus query.")
                    return
                }
                let target = WindowTarget(observed: observation)
                server?.send(.focusedWindowQueryReply(id: request, target: target))
                server?.send(.focusedWindowChanged(unsolicited))
            }
            let line = #"{"cmd":"query-focused-window","id":\#(id)}"# + "\n"
            try await peer.write(Data(line.utf8))
            let response = Data(try await peer.read().utf8)
            let reply = try JSONDecoder().decode(Message.self, from: response)
            if let expected {
                #expect(reply == Message(event: "focused-window-query-response", id: id,
                                         windowId: expected.windowId, pid: expected.pid))
            } else {
                #expect(reply == Message(event: "focused-window-query-empty", id: id, windowId: nil, pid: nil))
                let fields = try #require(try JSONSerialization.jsonObject(with: response) as? [String: Any])
                #expect(Set(fields.keys) == ["event", "id"])
            }
            let change = try JSONDecoder().decode(Message.self, from: Data(try await peer.read().utf8))
            #expect(change == Message(event: "focused-window-changed", id: nil, windowId: 8, pid: 9))
        }
        try await peer.close()
    }

    @Test static func checkTitleEvent() throws {
        let target = try #require(WindowTarget(observed: (7, 42)))
        for title: String? in ["HMRC tax filing system in Rust", "", nil] {
            let data = try JSONEncoder().encode(IPCEvent.windowTitleChanged(target, title: title))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["event"] as? String == "window-title-changed")
            #expect(object["windowId"] as? Int == 7 && object["pid"] as? Int == 42)
            #expect(object["title"] as? String == title)
        }
    }

    // MARK: OverlayScreenEntry wire

    @Test static func checkOverlayScreenWire() {
        for active in [true, false] {
            let entry = OverlayScreenEntry(screenId: 1, frame: .zero, workspaceTag: "2", isActive: active, windows: [])
            let data = try! JSONEncoder().encode(entry)
            let back = try! JSONDecoder().decode(OverlayScreenEntry.self, from: data)
            #expect(back.isActive == active && back.screenId == 1 && back.workspaceTag == "2", "\(active)")
        }
    }

    // MARK: Parking geometry

    @Test @MainActor static func parkedWindowsGetATwoSecondWatch() {
        let end = WindowServer.parkWatchDelays.reduce(Duration.zero, +)
        #expect(end == .seconds(2), "A silent return after 1.5 seconds needs a final observation.")
    }

    @Test static func checkParkGeometry() {
        func info(_ id: Int, _ frame: CGRect) -> ScreenInfo {
            ScreenInfo(screenId: id, frame: frame, uuid: "u\(id)", name: "s\(id)", role: .primary)
        }
        let size = CGSize(width: 400, height: 300)
        let left = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let right = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let pair = [info(0, left), info(1, right)]

        func parked(_ origin: CGPoint, _ screens: [ScreenInfo]) -> Bool {
            isAlreadyParked(CGRect(origin: origin, size: size), screens: screens)
        }

        // alone: the bottom-right corner
        let solo = [info(0, left)]
        #expect(parkOrigin(for: left, among: solo, windowSize: size) == CGPoint(x: 999, y: 799))

        // beside another screen: the bottom-right corner would leave a row
        // on the neighbour, so the window hangs off the free left edge
        #expect(parkOrigin(for: left, among: pair, windowSize: size) == CGPoint(x: -399, y: 799))
        #expect(parkOrigin(for: right, among: pair, windowSize: size) == CGPoint(x: 1999, y: 799))

        // whatever is picked reads as parked, and a flush tile does not
        #expect(parked(parkOrigin(for: left, among: pair, windowSize: size), pair))
        #expect(!isAlreadyParked(CGRect(x: 0, y: 0, width: 500, height: 800), screens: pair), "half tile is not parked")
        #expect(!isAlreadyParked(left, screens: pair), "full screen is not parked")
        #expect(!isAlreadyParked(CGRect(x: 1000, y: 0, width: 500, height: 800), screens: pair),
                     "a tile at the right screen's left edge is not parked")

        // three in a row, bottoms aligned: the outer screens use their free
        // edges; the middle one has none, keeps the window's size, and
        // parks at its own bottom-right corner (a one-point row on the
        // right neighbour, nothing more)
        let third = CGRect(x: 2000, y: 0, width: 1000, height: 800)
        let row = [info(0, left), info(1, right), info(2, third)]
        #expect(parkOrigin(for: left, among: row, windowSize: size) == CGPoint(x: -399, y: 799))
        #expect(parkOrigin(for: third, among: row, windowSize: size) == CGPoint(x: 2999, y: 799))
        let mid = parkOrigin(for: right, among: row, windowSize: size)
        // A window pulled up from the middle one's corner would cover a
        // neighbour; from the fallback it shows a sliver however far it goes.
        for s in row {
            let free = fallbackParkOrigin(for: s.frame, among: row, windowSize: size)!
            for y in stride(from: 0, through: free.y, by: 50) {
                #expect(parked(CGPoint(x: free.x, y: y), row), "\(s.screenId) at \(y)")
            }
        }
        #expect(mid == CGPoint(x: 1999, y: 799), "\(mid)")
        #expect(parked(mid, row))
        #expect(homeScreen(for: CGRect(origin: mid, size: size), among: row)?.screenId == 1,
                     "the middle screen's park still belongs to the middle screen")

        // three in a row, the middle one shorter than both neighbours: its
        // own corners would put the window in full view on a neighbour, so
        // it parks at the nearest display corner that shows nothing
        let tallL = CGRect(x: 0, y: 0, width: 1000, height: 1200)
        let short = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let tallR = CGRect(x: 2000, y: 0, width: 1000, height: 1200)
        let valley = [info(0, tallL), info(1, short), info(2, tallR)]
        let out = parkOrigin(for: short, among: valley, windowSize: size)
        #expect(parked(out, valley), "\(out)")
        #expect(!valley.contains { $0.screenId == 1 && $0.frame.intersects(CGRect(origin: out, size: size)) },
                     "parked on a neighbour's corner, off its own screen: \(out)")

        // a laptop below a row of three: every screen still gets a park
        // that keeps the window's size
        let below = CGRect(x: 1000, y: 800, width: 1000, height: 700)
        let stacked = row + [info(3, below)]
        for s in stacked {
            #expect(parked(parkOrigin(for: s.frame, among: stacked, windowSize: size), stacked), "\(s.screenId)")
        }
    }

    // MARK: Windows that have just appeared

    @Test static func checkWindowReading() {
        func window(subrole: String? = "AXStandardWindow", dialog: Bool = false,
                    fixed: Bool = false, fullscreen: Bool = true) -> WindowInfo {
            WindowInfo(windowId: 1, pid: 1, title: nil, appName: nil, bundleId: nil, subrole: subrole,
                       isDialog: dialog, isFixedSize: fixed, hasCloseButton: true,
                       hasFullscreenButton: fullscreen, frame: .zero)
        }
        // an ordinary window that can be tiled is reported at once
        #expect(!shouldReadAgain(window(), reads: 1))
        // one that says it cannot is doubted, a bounded number of times
        #expect(shouldReadAgain(window(fixed: true), reads: 1))
        #expect(shouldReadAgain(window(fullscreen: false), reads: maxWindowReads - 1))
        #expect(!shouldReadAgain(window(fixed: true, fullscreen: false), reads: maxWindowReads))
        // a dialog, or anything that is not an ordinary window, is not
        #expect(!shouldReadAgain(window(subrole: "AXDialog", dialog: true, fixed: true, fullscreen: false), reads: 1))
        #expect(!shouldReadAgain(window(subrole: nil, fixed: true), reads: 1))
    }

    // MARK: Parked window home

    @Test static func checkParkedHome() {
        func info(_ id: Int, _ frame: CGRect) -> ScreenInfo {
            ScreenInfo(screenId: id, frame: frame, uuid: "u\(id)", name: "s\(id)", role: .primary)
        }
        let screens = [info(0, CGRect(x: 0, y: 0, width: 1000, height: 800)),
                       info(1, CGRect(x: 1000, y: 0, width: 1000, height: 800))]
        // the corner parks chosen by freeCorner resolve back to their own screen
        #expect(homeScreen(for: CGRect(x: 1999, y: 799, width: 400, height: 300), among: screens)?.screenId == 1)
        #expect(homeScreen(for: CGRect(x: -399, y: 799, width: 400, height: 300), among: screens)?.screenId == 0)
        // Disconnecting the parking display can leave no visible sliver.
        // On exit recover onto the nearest survivor regardless of list order.
        let detached = CGRect(x: 2800, y: 790, width: 400, height: 300)
        #expect(homeScreen(for: detached, among: screens)?.screenId == 1)
        #expect(homeScreen(for: detached, among: screens.reversed())?.screenId == 1)
        #expect(homeScreen(for: .zero, among: []) == nil)
        #expect(centeredFrame(of: CGSize(width: 400, height: 300), on: CGRect(x: 0, y: 0, width: 1000, height: 800))
            == CGRect(x: 300, y: 250, width: 400, height: 300))
        #expect(centeredFrame(of: CGSize(width: 400, height: 300), on: CGRect(x: 1000, y: 0, width: 1000, height: 800))
            == CGRect(x: 1300, y: 250, width: 400, height: 300))
    }
}
