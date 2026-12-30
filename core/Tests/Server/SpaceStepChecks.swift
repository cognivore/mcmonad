@testable import MCWindowServer
import Testing

enum SpaceStepChecks {
    @Test static func fullscreenTransitions() {
        let desktop = SpaceInfo(id: 1, isFullscreen: false)
        let second = SpaceInfo(id: 2, isFullscreen: false)
        let game = SpaceInfo(id: 26, isFullscreen: true)
        let film = SpaceInfo(id: 27, isFullscreen: true)

        // Out of a game: to a window on the desktop, or to an empty workspace.
        #expect(spaceStep(shown: [game], target: [desktop]) == .toDesktop)
        #expect(spaceStep(shown: [game], target: nil) == .toDesktop)
        // Back into it, or from it to another fullscreen window.
        #expect(spaceStep(shown: [desktop], target: [game]) == .toWindow)
        #expect(spaceStep(shown: [game], target: [film]) == .toWindow)
        // Between desktops.
        #expect(spaceStep(shown: [desktop], target: [second]) == .toWindow)

        // In view already, on every Space, or on none that is known.
        #expect(spaceStep(shown: [desktop], target: [desktop]) == .none)
        #expect(spaceStep(shown: [game], target: [game]) == .none)
        #expect(spaceStep(shown: [game], target: [desktop, game]) == .none)
        #expect(spaceStep(shown: [game], target: []) == .none)
        #expect(spaceStep(shown: [desktop], target: nil) == .none)
        // With a Space for each display, a window on any that shows is in view.
        #expect(spaceStep(shown: [desktop, second], target: [second]) == .none)
    }
}
