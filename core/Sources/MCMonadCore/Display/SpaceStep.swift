/// A macOS Space, as far as going to a window's Space needs to know it.
struct SpaceInfo: Equatable, Sendable {
    let id: UInt64
    /// A native fullscreen window has it to itself.
    let isFullscreen: Bool
}

/// What brings a window, or an empty workspace, into view.
enum SpaceStep: Equatable {
    /// It is in view, or nothing is known that would bring it there.
    case none
    /// Leave the fullscreen Space for the desktop.
    case toDesktop
    /// Go to the Space the window is on.
    case toWindow
}

/// The next step towards the Space that shows what the user asked for.
///
/// `shown` is the Space each display shows. `target` is the Spaces the window
/// asked for is on, or nil when an empty workspace was asked for: that is on
/// the desktop, so only a fullscreen Space is in its way.
///
/// From a fullscreen Space the desktop comes first even when the window is on
/// some other Space, because that step does not depend on which application
/// is in front.
func spaceStep(shown: [SpaceInfo], target: [SpaceInfo]?) -> SpaceStep {
    let inFullscreen = shown.contains(where: \.isFullscreen)
    guard let target else { return inFullscreen ? .toDesktop : .none }
    guard !target.isEmpty, !target.contains(where: shown.contains) else { return .none }
    let onDesktop = target.contains { !$0.isFullscreen }
    return inFullscreen && onDesktop ? .toDesktop : .toWindow
}
