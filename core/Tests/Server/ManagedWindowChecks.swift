import Foundation
@testable import MCWindowServer
import Testing

enum ManagedWindowChecks {
    private static func window(
        id: UInt32 = 7, pid: pid_t = 11, level: Int32 = 0,
        tags: UInt64 = 1, attributes: UInt32 = 2, parent: UInt32 = 0
    ) -> WindowSnapshot {
        WindowSnapshot(windowId: id, pid: pid, frame: .zero, level: level,
                       tags: tags, attributes: attributes, parentId: parent)
    }

    @Test static func documentsAndModalPanelsShareOneVisibilityRule() {
        for id: UInt32 in [1, .max / 2, 0x8000_0000, .max] {
            #expect(SkyLightQuery.windowNumber(id).uint32Value == id)
            #expect(window(id: id).isDocument)
        }
        #expect(window(level: 3, tags: 0x8000_0002).isDocument)
        #expect(window(level: 8, tags: 0x0040_0000_0000_0001, attributes: 0).isDocument)
        for invalid in [
            window(id: 0), window(pid: 0), window(pid: -1), window(level: 4),
            window(tags: 2), window(tags: 0x8000_0000), window(attributes: 0), window(parent: 1)
        ] {
            #expect(!invalid.isDocument)
        }
    }

    @Test static func focusObservationFollowsTheFirstAndLastWindowOfEachOwner() {
        // Compare the incremental observer updates with a fresh census after
        // every prefix of each four-step history over two IDs and two PIDs.
        for history in 0..<1296 {
            var windows = ManagedWindows()
            var expected: [UInt32: pid_t] = [:]
            var active: Set<pid_t> = []
            var code = history
            for _ in 0..<4 {
                let id = UInt32(code % 2 + 1)
                let pid = [nil, pid_t(11), pid_t(22)][(code / 2) % 3]
                code /= 6
                expected[id] = pid
                for effect in windows.setOwner(pid, for: id) {
                    switch effect {
                    case .start(let p):
                        let fresh = active.insert(p).inserted
                        #expect(fresh)
                    case .stop(let p):
                        let old = active.remove(p)
                        #expect(old == p)
                    }
                }
                #expect(Set(expected.values) == active)
                #expect(Set(expected.keys) == Set(windows.ids))
                #expect(windows[id] == expected[id])
            }
        }
    }

    @Test static func onlyPeriodicMissesRetireAHiddenPanel() {
        let hidden = SkyLightQuery.Observation.present(window(attributes: 0))
        var windows = ManagedWindows()
        _ = windows.setOwner(11, for: 7)
        for tick in 1...5 {
            for _ in 0..<12 {
                let early = windows.retirement(of: 7, after: hidden, during: .activation) { _ in
                    Issue.record("Activation should not need an AX round-trip.")
                    return false
                }
                #expect(early == nil)
            }
            let result = windows.retirement(of: 7, after: hidden, during: .sweep) { _ in false }
            #expect(result == (tick == 5 ? .hidden : nil))
        }
    }

    @Test static func aTransientLossOfVisibilityDoesNotEvictALiveWindow() {
        let hidden = SkyLightQuery.Observation.present(window(attributes: 0))
        var windows = ManagedWindows()
        _ = windows.setOwner(11, for: 7)
        for recovery in [hidden, .present(window()), .unavailable(.disconnected),
                         .unavailable(.query), .unavailable(.iterator), .unavailable(.identity)] {
            for _ in 0..<4 {
                let result = windows.retirement(of: 7, after: hidden, during: .sweep) { _ in false }
                #expect(result == nil)
            }
            let result = windows.retirement(of: 7, after: recovery, during: .sweep) { pid in
                #expect(recovery == hidden)
                return pid == 11
            }
            #expect(result == nil)
        }
        let replaced = windows.retirement(of: 7, after: .present(window(pid: 22)), during: .activation) { _ in true }
        #expect(replaced == .replaced)
        _ = windows.setOwner(22, for: 7)
        let gone = windows.retirement(of: 7, after: .gone, during: .sweep) { _ in true }
        #expect(gone == .gone)
    }
}
