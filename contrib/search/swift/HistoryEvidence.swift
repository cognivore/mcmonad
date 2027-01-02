/// The selected history for a single question. The index formats the
/// timestamps with the same clock as its lines. No raw activity dates,
/// captured frames or references to a live index leave that selection.
package struct HistoryEvidence: Equatable, Sendable {
    package let windows: [UInt32: ForWindow]
    package let closed: [Closed]

    package init(windows: [UInt32: ForWindow], closed: [Closed]) {
        self.windows = windows
        self.closed = closed
    }

    /// A window closed within the last day, with what it said.
    package struct Closed: Encodable, Equatable, Sendable {
        package let id: UInt32
        package let app: String
        package let title: String
        package let workspace: String?
        package let closedAt: String
        package let earlier: [String]

        package init(id: UInt32, app: String, title: String, workspace: String?, closedAt: String, earlier: [String]) {
            self.id = id
            self.app = app
            self.title = title
            self.workspace = workspace
            self.closedAt = closedAt
            self.earlier = earlier
        }
    }

    /// What the history adds to one window.
    package struct ForWindow: Equatable, Sendable {
        package let earlier: [String]
        package let lastActive: String?
        package let activeMinutes: Int

        package init(earlier: [String], lastActive: String?, activeMinutes: Int) {
            self.earlier = earlier
            self.lastActive = lastActive
            self.activeMinutes = activeMinutes
        }
    }
}
