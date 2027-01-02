import CoreGraphics
import Foundation

// MARK: - SkyLight event type enum

enum CGSEventType: UInt32, CaseIterable, Sendable {
    case windowClosed = 804
    case windowMoved = 806
    case windowResized = 807
    case windowTitleChanged = 1322
    case spaceWindowCreated = 1325
    case spaceWindowDestroyed = 1326
    case frontmostApplicationChanged = 1508
    case all = 0xFFFF_FFFF
}

enum NotificationChange: String { case install, remove }

enum RegistrationFailure: Error, CustomStringConvertible {
    case noConnection
    case refused(Int32)

    static func check(_ status: Int32) throws(RegistrationFailure) {
        guard status == 0 else { throw .refused(status) }
    }

    var description: String {
        switch self {
        case .noConnection: "SkyLight has no main connection for window events"
        case .refused(let code): "SkyLight refused the notification request with status \(code)"
        }
    }
}

// MARK: - Window server snapshot

struct WindowSnapshot: Equatable, Sendable {
    let windowId: UInt32
    let pid: pid_t
    let frame: CGRect
    let level: Int32
    let tags: UInt64
    let attributes: UInt32
    let parentId: UInt32
}

// Read the entire required surface before publishing any function pointers.
// Both spellings of the removal APIs have shipped.
enum SkyLightSymbol: String, CaseIterable {
    case SLSMainConnectionID, SLSDisableUpdate, SLSReenableUpdate, SLSGetWindowBounds
    case SLSWindowQueryWindows, SLSWindowQueryResultCopyWindows
    case SLSWindowIteratorAdvance, SLSWindowIteratorGetBounds
    case SLSWindowIteratorGetWindowID, SLSWindowIteratorGetPID, SLSWindowIteratorGetLevel
    case SLSWindowIteratorGetTags, SLSWindowIteratorGetAttributes, SLSWindowIteratorGetParentID
    case SLSRegisterConnectionNotifyProc, SLSUnregisterConnectionNotifyProc
    case SLSRequestNotificationsForWindows, SLSRegisterNotifyProc, SLSUnregisterNotifyProc
    case SLSCopySpacesForWindows, SLSCopyManagedDisplaySpaces, SLSSpaceGetType

    private var names: [String] {
        switch self {
        case .SLSUnregisterConnectionNotifyProc: [rawValue, "SLSRemoveConnectionNotifyProc"]
        case .SLSUnregisterNotifyProc: [rawValue, "SLSRemoveNotifyProc"]
        default: [rawValue]
        }
    }

    struct Missing: Error {
        let names: [String]
    }

    static func resolve<Address>(_ lookup: (String) -> Address?) throws(Missing) -> [Self: Address] {
        var addresses = [Self: Address]()
        var missing = [String]()
        for symbol in allCases {
            for name in symbol.names {
                if let address = lookup(name) {
                    addresses[symbol] = address
                    break
                }
            }
            if addresses[symbol] == nil { missing.append(symbol.names.joined(separator: " or ")) }
        }
        guard missing.isEmpty else { throw Missing(names: missing) }
        return addresses
    }
}

// MARK: - SkyLight private framework bindings

/// Loads SkyLight private framework symbols via dlopen/dlsym.
/// Fatal error if symbols cannot be resolved — SkyLight is required on Tahoe+.
/// All function pointers are `@convention(c)`.
final class SkyLight: Sendable {
    static let shared = SkyLight()

    typealias ConnectionNotifyCallback = @convention(c) (
        UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32
    ) -> Void

    typealias NotifyCallback = @convention(c) (
        UInt32, UnsafeMutableRawPointer?, Int, Int32
    ) -> Void

    // MARK: - Direct C bindings

    let getMainConnectionID: @Sendable @convention(c) () -> Int32
    let queryWindows: @Sendable @convention(c) (Int32, CFArray, UInt32) -> Unmanaged<CFTypeRef>?
    let queryResultCopyWindows: @Sendable @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    let iteratorAdvance: @Sendable @convention(c) (CFTypeRef) -> Bool
    let iteratorGetWindowID: @Sendable @convention(c) (CFTypeRef) -> UInt32
    let iteratorGetPID: @Sendable @convention(c) (CFTypeRef) -> Int32
    let iteratorGetBounds: @Sendable @convention(c) (CFTypeRef) -> CGRect
    let iteratorGetLevel: @Sendable @convention(c) (CFTypeRef) -> Int32
    let iteratorGetTags: @Sendable @convention(c) (CFTypeRef) -> UInt64
    let iteratorGetAttributes: @Sendable @convention(c) (CFTypeRef) -> UInt32
    let iteratorGetParentID: @Sendable @convention(c) (CFTypeRef) -> UInt32

    // MARK: - Private C bindings (wrapped below)

    private let _disableUpdate: @Sendable @convention(c) (Int32) -> Void
    private let _reenableUpdate: @Sendable @convention(c) (Int32) -> Void
    private let _getWindowBounds: @Sendable @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> CGError
    private let _copySpacesForWindows: @Sendable @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private let _copyManagedDisplaySpaces: @Sendable @convention(c) (Int32) -> Unmanaged<CFArray>?
    private let _spaceGetType: @Sendable @convention(c) (Int32, UInt64) -> Int32
    private let _registerConnectionNotifyProc: @Sendable @convention(c) (
        Int32, ConnectionNotifyCallback, UInt32, UnsafeMutableRawPointer?
    ) -> Int32
    private let _unregisterConnectionNotifyProc: @Sendable @convention(c) (
        Int32, ConnectionNotifyCallback, UInt32
    ) -> Int32
    private let _requestNotificationsForWindows: @Sendable @convention(c) (
        Int32, UnsafePointer<UInt32>, Int32
    ) -> Int32
    private let _registerNotifyProc: @Sendable @convention(c) (
        NotifyCallback, UInt32, UnsafeMutableRawPointer?
    ) -> Int32
    private let _unregisterNotifyProc: @Sendable @convention(c) (
        NotifyCallback, UInt32, UnsafeMutableRawPointer?
    ) -> Int32

    private init() {
        // Keep the handle open for the process lifetime, as long as these
        // C functions and their registered callbacks can still be called.
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            fatalError("Cannot observe windows. McMonad requires SkyLight on macOS Tahoe or later.")
        }
        let addresses: [SkyLightSymbol: UnsafeMutableRawPointer]
        do {
            addresses = try SkyLightSymbol.resolve { dlsym(library, $0) }
        } catch {
            fatalError("SkyLight missing required symbols: \(error.names.joined(separator: ", "))")
        }

        // Swift cannot verify a private C ABI. Keep one declaration per
        // signature and restrict the cast to resolved, non-null addresses.
        func load<T>(_ symbol: SkyLightSymbol) -> T {
            guard let pointer = addresses[symbol] else {
                fatalError("SkyLight lost required symbol \(symbol.rawValue) before startup")
            }
            return unsafeBitCast(pointer, to: T.self)
        }

        getMainConnectionID = load(.SLSMainConnectionID)
        queryWindows = load(.SLSWindowQueryWindows)
        queryResultCopyWindows = load(.SLSWindowQueryResultCopyWindows)
        iteratorAdvance = load(.SLSWindowIteratorAdvance)
        _disableUpdate = load(.SLSDisableUpdate)
        _reenableUpdate = load(.SLSReenableUpdate)
        iteratorGetBounds = load(.SLSWindowIteratorGetBounds)
        iteratorGetWindowID = load(.SLSWindowIteratorGetWindowID)
        iteratorGetPID = load(.SLSWindowIteratorGetPID)
        iteratorGetLevel = load(.SLSWindowIteratorGetLevel)
        iteratorGetTags = load(.SLSWindowIteratorGetTags)
        iteratorGetAttributes = load(.SLSWindowIteratorGetAttributes)
        iteratorGetParentID = load(.SLSWindowIteratorGetParentID)
        _getWindowBounds = load(.SLSGetWindowBounds)
        _registerConnectionNotifyProc = load(.SLSRegisterConnectionNotifyProc)
        _unregisterConnectionNotifyProc = load(.SLSUnregisterConnectionNotifyProc)
        _requestNotificationsForWindows = load(.SLSRequestNotificationsForWindows)
        _registerNotifyProc = load(.SLSRegisterNotifyProc)
        _unregisterNotifyProc = load(.SLSUnregisterNotifyProc)
        _copySpacesForWindows = load(.SLSCopySpacesForWindows)
        _copyManagedDisplaySpaces = load(.SLSCopyManagedDisplaySpaces)
        _spaceGetType = load(.SLSSpaceGetType)
    }

    // MARK: - Window bounds

    func getWindowBounds(_ wid: UInt32) -> CGRect? {
        let cid = getMainConnectionID()
        guard cid != 0 else { return nil }
        var rect = CGRect.zero
        guard _getWindowBounds(cid, wid, &rect) == .success else { return nil }
        return rect
    }

    // MARK: - Spaces

    /// The Spaces a window is on now. A window ordered out keeps the Space
    /// it was last on; one never ordered in, or gone, is on none.
    func spaces(of windowId: UInt32) -> [UInt64] {
        let allSpaces: Int32 = 0x7
        let windows = [NSNumber(value: windowId)] as CFArray
        guard let spaces = _copySpacesForWindows(getMainConnectionID(), allSpaces, windows)?
            .takeRetainedValue() as? [NSNumber]
        else { return [] }
        return spaces.map(\.uint64Value)
    }

    /// The Space each display is showing. (One for all of them unless
    /// "Displays have separate Spaces" is on.)
    func shownSpaces() -> [SpaceInfo] {
        guard let displays = _copyManagedDisplaySpaces(getMainConnectionID())?
            .takeRetainedValue() as? [[String: Any]]
        else { return [] }
        return displays.compactMap { display in
            guard let current = display["Current Space"] as? [String: Any],
                  let id = current["id64"] as? NSNumber
            else { return nil }
            return spaceInfo(id.uint64Value)
        }
    }

    func spaceInfos(of windowId: UInt32) -> [SpaceInfo] {
        spaces(of: windowId).map(spaceInfo)
    }

    private func spaceInfo(_ id: UInt64) -> SpaceInfo {
        let fullscreen: Int32 = 4
        return SpaceInfo(id: id, isFullscreen: _spaceGetType(getMainConnectionID(), id) == fullscreen)
    }

    // MARK: - Display updates

    func disableUpdate() {
        _disableUpdate(getMainConnectionID())
    }

    func reenableUpdate() {
        _reenableUpdate(getMainConnectionID())
    }

    // MARK: - Window title (via CGWindowListCopyWindowInfo)

    func getWindowTitle(_ windowId: UInt32) -> String? {
        guard let windowList = CGWindowListCopyWindowInfo(
            .optionIncludingWindow,
            CGWindowID(windowId)
        ) as? [[String: Any]],
              let title = windowList.first?[kCGWindowName as String] as? String
        else { return nil }
        return title
    }

    // MARK: - Notifications

    // Keep a single C function pointer per ABI for both installation and removal.
    private static let connectionEvent: ConnectionNotifyCallback = { type, data, length, _, _ in
        handleRawEvent(eventType: type, data: data, length: length)
    }
    private static let globalEvent: NotifyCallback = { type, data, length, _ in
        handleRawEvent(eventType: type, data: data, length: length)
    }

    func change(_ action: NotificationChange, event: CGSEventType, connection cid: Int32)
        throws(RegistrationFailure) {
        let status: Int32
        if event == .windowClosed {
            let update = action == .install ? _registerNotifyProc : _unregisterNotifyProc
            status = update(Self.globalEvent, event.rawValue, UnsafeMutableRawPointer(bitPattern: Int(cid)))
        } else {
            guard cid != 0 else { throw .noConnection }
            status = action == .install
                ? _registerConnectionNotifyProc(cid, Self.connectionEvent, event.rawValue, nil)
                : _unregisterConnectionNotifyProc(cid, Self.connectionEvent, event.rawValue)
        }
        try RegistrationFailure.check(status)
    }

    func subscribe(to window: UInt32) throws(RegistrationFailure) {
        let cid = getMainConnectionID()
        guard cid != 0 else { throw .noConnection }
        let status = withUnsafePointer(to: window) { _requestNotificationsForWindows(cid, $0, 1) }
        try RegistrationFailure.check(status)
    }
}
