// Compiled with SpaceStep.swift and run by the Nix package checkPhase.
@main
enum SpaceStepChecks {
    static func main() {
        let desktop = SpaceInfo(id: 1, isFullscreen: false)
        let second = SpaceInfo(id: 2, isFullscreen: false)
        let game = SpaceInfo(id: 26, isFullscreen: true)
        let film = SpaceInfo(id: 27, isFullscreen: true)

        // Out of a game: to a window on the desktop, or to an empty workspace.
        precondition(spaceStep(shown: [game], target: [desktop]) == .toDesktop)
        precondition(spaceStep(shown: [game], target: nil) == .toDesktop)
        // Back into it, or from it to another fullscreen window.
        precondition(spaceStep(shown: [desktop], target: [game]) == .toWindow)
        precondition(spaceStep(shown: [game], target: [film]) == .toWindow)
        // Between desktops.
        precondition(spaceStep(shown: [desktop], target: [second]) == .toWindow)

        // In view already, on every Space, or on none that is known.
        precondition(spaceStep(shown: [desktop], target: [desktop]) == .none)
        precondition(spaceStep(shown: [game], target: [game]) == .none)
        precondition(spaceStep(shown: [game], target: [desktop, game]) == .none)
        precondition(spaceStep(shown: [game], target: []) == .none)
        precondition(spaceStep(shown: [desktop], target: nil) == .none)
        // With a Space for each display, a window on any that shows is in view.
        precondition(spaceStep(shown: [desktop, second], target: [second]) == .none)
        print("Space step checks passed")
    }
}
