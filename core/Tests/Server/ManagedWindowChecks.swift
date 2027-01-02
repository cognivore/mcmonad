import Foundation
import MCWindowModel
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

    private static func reading(id: UInt32 = 7, pid: pid_t = 11, close: Bool = true,
                                fixed: Bool = false, bundle: String? = nil) -> WindowInfo {
        WindowInfo(windowId: id, pid: pid, title: nil, appName: nil, bundleId: bundle,
                   subrole: "AXStandardWindow", isDialog: false, isFixedSize: fixed,
                   hasCloseButton: close, hasFullscreenButton: true, frame: .zero)
    }

    @Test static func delayedReadsBelongToOneDiscoveryEvenWhenTheOwnerReturns() {
        var policy = WindowAdmission()
        let a = window()
        let b = window(pid: 12)
        guard case .reread(let first) = policy.inspect(a, reading(fixed: true), reads: 1) else {
            Issue.record("A new fixed-size document must settle before admission.")
            return
        }
        #expect(policy.settling(a))
        #expect(!policy.settling(b))
        guard case .deferred = policy.inspect(b, nil, reads: 1),
              case .reread(let second) = policy.inspect(a, reading(fixed: true), reads: 1) else {
            Issue.record("An unreadable replacement must yield to a new owner.")
            return
        }
        let stale = policy.take(first)
        #expect(!stale)
        #expect(policy.settling(a))
        policy.forget(a.windowId)
        guard case .reread(let last) = policy.inspect(a, reading(fixed: true), reads: 1) else {
            Issue.record("The recreated document must get a fresh settling period.")
            return
        }
        let resumed = [second, last, last].map { policy.take($0) }
        #expect(resumed == [false, true, false])
        #expect(!policy.settling(a))
    }

    @Test static func discoveryRetriesMissesThenWaitsBetweenPersistentFailures() {
        var policy = WindowAdmission()
        let snap = window()
        for ticks: UInt64 in [1, 2, 4, 8, 15, 15] {
            #expect(policy.due(snap))
            guard case .deferred(.unavailable, let delay) = policy.inspect(snap, nil, reads: 1) else {
                Issue.record("A missing AX window must wait for another observation")
                return
            }
            #expect(delay == ticks)
            #expect(policy.due(window(pid: 12)))
            for _ in 0..<ticks {
                #expect(!policy.due(snap))
                policy.beginSweep()
            }
        }
        guard case .accept(let owner) = policy.inspect(snap, reading(), reads: 1) else {
            Issue.record("A confirmed document should be offered to the brain")
            return
        }
        #expect(owner.pid == snap.pid && policy.due(snap))
        guard case .deferred(.noCloseButton, 1) = policy.inspect(snap, reading(close: false), reads: 1)
        else { Issue.record("A confirmed owner must start a fresh retry budget"); return }
        policy.forget(snap.windowId)
        #expect(policy.due(snap))
    }

    @Test static func discoveryNeverBorrowsAnotherWindowOrAdmitsSystemAlerts() {
        var policy = WindowAdmission()
        let snap = window()
        for wrong in [reading(id: 8), reading(pid: 12)] {
            guard case .deferred(.unavailable, _) = policy.inspect(snap, wrong, reads: 1)
            else { Issue.record("Mismatched observation must never be published"); return }
        }
        for bundle in ["com.apple.UserNotificationCenter", "com.apple.notificationcenterui"] {
            guard case .deferred(.systemUI, 15) = policy.inspect(snap, reading(bundle: bundle), reads: 1)
            else { Issue.record("System alerts are excluded even when closable"); return }
        }
        let replaced = window(pid: 12)
        guard case .deferred(.unavailable, 1) = policy.inspect(replaced, nil, reads: 1)
        else { Issue.record("A reused window ID must have its own budget"); return }
    }

    @Test static func discoveryDropsTheOldestMissWhenTheCacheIsFull() {
        var policy = WindowAdmission()
        let first = window(id: 1)
        _ = policy.inspect(first, reading(id: 1, bundle: "com.apple.notificationcenterui"), reads: 1)
        policy.beginSweep()
        for id: UInt32 in 2...1024 { _ = policy.inspect(window(id: id), nil, reads: 1) }
        #expect(!policy.due(first))
        _ = policy.inspect(window(id: 1025), nil, reads: 1)
        #expect(policy.due(first))
        #expect((2...1025).allSatisfy { !policy.due(window(id: $0)) })
    }

    @Test static func discoveryRechecksCapabilitiesOnEitherArrivalPath() {
        var policy = WindowAdmission()
        let snap = window()
        for i in 1..<maxWindowReads {
            guard case .reread = policy.inspect(snap, reading(fixed: true), reads: i)
            else { Issue.record("An ordinary document can still be opening"); return }
        }
        guard case .accept(let info) = policy.inspect(snap, reading(fixed: true), reads: maxWindowReads)
        else { Issue.record("A limited window must eventually be reported"); return }
        #expect(info.isFixedSize)
        guard case .accept(let ready) = policy.inspect(snap, reading(), reads: 2)
        else { Issue.record("Report a confirmed document without another delay"); return }
        #expect(!ready.isFixedSize)
    }

    @Test static func documentsAndModalPanelsShareOneVisibilityRule() {
        for id: UInt32 in [1, .max / 2, 0x8000_0000, .max] {
            #expect(SkyLightQuery.windowNumber(id).uint32Value == id)
            #expect(window(id: id).isDocument)
        }
        #expect(!window(pid: 11).isClientWindow(of: 11))
        #expect(window(pid: 12).isClientWindow(of: 11))
        #expect(window(level: 3, tags: 0x8000_0002).isDocument)
        #expect(window(level: 8, tags: 0x0040_0000_0000_0001, attributes: 0).isDocument)
        for invalid in [
            window(id: 0), window(pid: 0), window(pid: -1), window(level: 4),
            window(tags: 2), window(tags: 0x8000_0000), window(attributes: 0), window(parent: 1)
        ] {
            #expect(!invalid.isDocument)
            #expect(!invalid.isClientWindow(of: 42))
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

    @Test static func reconnectKeepsObserversButReportsMissingWindowsToTheNextBrain() {
        var windows = ManagedWindows()
        let visible = window(), missing = window(id: 8)
        _ = windows.setOwner(11, for: 7)
        _ = windows.setOwner(11, for: 8)
        for _ in 1...3 {
            windows.beginSession()
            // The first enumeration resolved one AX window but not its sibling.
            let reported = windows.setOwner(11, for: 7)
            #expect(reported.isEmpty)
            #expect(!windows.needsReport(visible))
            #expect(windows.needsReport(missing))
            #expect(windows.target(8)?.pid == 11)
            #expect(!windows.needsReport(window(id: 8, pid: 22)))

            // A successful SkyLight sighting doesn't deliver a missing AX record.
            let result = windows.retirement(of: 8, after: .present(missing), during: .sweep) { _ in false }
            #expect(result == nil)
            #expect(windows.needsReport(missing))
            let recovered = windows.setOwner(11, for: 8)
            #expect(recovered.isEmpty)
            #expect(!windows.needsReport(missing))
        }
        windows.beginSession()
        let actions = windows.setOwner(nil, for: 8) + windows.setOwner(nil, for: 7)
        #expect(actions == [.stop(11)])
        #expect(windows.needsReport(window(id: 8, pid: 22)))
    }

    @Test static func recoveryUsesLiveMetadataAndNeverBypassesAdmissionForANewOwner() throws {
        var policy = WindowAdmission()
        let old = try #require(WindowTarget(observed: (7, 11)))
        guard case .deferred(.unavailable, 1) = policy.inspect(window(), nil, reads: 1, restoring: old),
              case .deferred(.unavailable, 2) = policy.inspect(window(), reading(pid: 12), reads: 1, restoring: old),
              case .accept(let live) = policy.inspect(window(), reading(close: false), reads: 1, restoring: old),
              case .deferred(.noCloseButton, 1) = policy.inspect(
                window(pid: 12), reading(pid: 12, close: false), reads: 1, restoring: old)
        else { Issue.record("Only a confirmed, previously admitted owner may resume."); return }
        #expect(live.pid == old.pid && !live.hasCloseButton)
        let alert = reading(bundle: "com.apple.notificationcenterui")
        guard case .deferred(.systemUI, 15) = policy.inspect(window(), alert, reads: 1, restoring: old)
        else { Issue.record("A system alert cannot satisfy a missing document."); return }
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
