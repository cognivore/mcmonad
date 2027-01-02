@testable import MCQuery
@testable import MCWindowModel
import Foundation
import Testing

enum QueryChecks {
    @Test static func answersFollowTheOldestMatchingWaiter() {
        let calls = PendingReplies<Int, [UInt32]>()
        let immediate = DispatchTimeInterval.milliseconds(0)
        let first = calls.query(1, timeout: immediate) {
            let other = calls.query(2, timeout: immediate) {
                let last = calls.query(1, timeout: immediate) {
                    #expect(calls.deliver([11], matching: { $0 == 1 }) == 1)
                    #expect(calls.deliver([], matching: { $0 == 1 }) == 1)
                    #expect(calls.deliver([99], matching: { $0 == 1 }) == nil)
                    #expect(calls.deliver([22], matching: { $0 == 2 }) == 2)
                }
                guard case .received([]) = last else {
                    Issue.record("The second waiter must receive a valid empty reply.")
                    return
                }
            }
            guard case .received([22]) = other else {
                Issue.record("An overlapping request for another screen lost its reply.")
                return
            }
        }
        guard case .received([11]) = first else {
            Issue.record("The oldest request did not keep its original answer.")
            return
        }
        let expired = calls.query(1, timeout: immediate) {}
        guard case .timedOut = expired else {
            Issue.record("An expired waiter inherited a previous answer.")
            return
        }
        #expect(calls.deliver([99], matching: { _ in true }) == nil)
    }

    // MARK: Query socket lookup
}
