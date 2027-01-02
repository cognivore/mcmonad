import CoreGraphics
import Foundation
import os

// MARK: - Decoded event types

enum CGSWindowEvent: Equatable, Sendable {
    case created(windowId: UInt32, spaceId: UInt64)
    case destroyed(windowId: UInt32, spaceId: UInt64)
    case frameChanged(windowId: UInt32)
    case closed(windowId: UInt32)
    case frontAppChanged(pid: pid_t)
    case titleChanged(windowId: UInt32)
}

/// One entry per pending frame, in arrival order with all other events.
/// A close invalidates that one slot. A reused ID gets a new slot.
struct SkyLightBatch: Sendable {
    private var events: [CGSWindowEvent?] = []
    private var frames: [UInt32: Int] = [:]

    /// Only the first arrival needs to wake the main run loop.
    mutating func append(_ event: CGSWindowEvent) -> Bool {
        switch event {
        case .frameChanged(let id):
            guard frames[id] == nil else { return false }
            frames[id] = events.count
        case .destroyed(let id, _), .closed(let id):
            if let index = frames.removeValue(forKey: id) { events[index] = nil }
        case .created, .frontAppChanged, .titleChanged:
            break
        }
        events.append(event)
        return events.count == 1
    }

    mutating func take() -> [CGSWindowEvent?] {
        let ready = events
        events.removeAll(keepingCapacity: true)
        frames.removeAll(keepingCapacity: true)
        return ready
    }
}

@MainActor
final class SkyLightEventObserver {
    typealias Change = @MainActor @Sendable (NotificationChange, CGSEventType, Int32) throws(RegistrationFailure) -> Void
    nonisolated static let shared = SkyLightEventObserver(change: SkyLight.shared.change)

    private let logger = Logger(subsystem: "com.mcmonad.core", category: "SkyLightEventObserver")
    private let change: Change
    private var connections: [CGSEventType: Int32] = [:]
    private var listener: (id: UUID, send: (CGSWindowEvent) -> Void)?
    private nonisolated let pending = OSAllocatedUnfairLock<SkyLightBatch?>(initialState: nil)

    nonisolated init(change: @escaping Change) {
        self.change = change
    }

    // Register and unregister on the owning connection. Never hold the
    // pending-events lock across a native call that can invoke us back.
    private func update(_ action: NotificationChange, event: CGSEventType, connection: Int32) {
        do {
            try change(action, event, connection)
            connections[event] = action == .install ? connection : nil
        } catch {
            logger.error("Could not \(action.rawValue) event \(event.rawValue) on connection \(connection): \(error.description, privacy: .public)")
        }
    }

    func start(on connection: Int32, receive: @escaping (CGSWindowEvent) -> Void) {
        guard listener == nil else { return }
        for event in CGSEventType.allCases where event != .all && connections[event] == nil {
            update(.install, event: event, connection: connection)
        }
        guard !connections.isEmpty else {
            logger.error("Event observer failed to register any callbacks")
            return
        }
        listener = (UUID(), receive)
        pending.withLock { $0 = SkyLightBatch() }
        logger.info("Event observer started with \(self.connections.count) registrations")
    }

    func stop() {
        pending.withLock { $0 = nil }
        listener = nil
        for (event, connection) in connections {
            update(.remove, event: event, connection: connection)
        }
    }

    nonisolated func enqueue(_ event: CGSWindowEvent) -> Bool {
        pending.withLock { $0?.append(event) == true }
    }

    func drain() {
        guard let listener else { return }
        let batch = pending.withLock { $0?.take() ?? [] }
        for case let event? in batch {
            guard self.listener?.id == listener.id else { return }
            listener.send(event)
        }
    }
}

// MARK: - Raw event decoding

enum DecodedSkyLightEvent: Equatable {
    case ignored
    case malformed
    case event(CGSWindowEvent)

    static func decode(_ rawType: UInt32, data: UnsafeRawPointer?, length: Int) -> Self {
        guard let type = CGSEventType(rawValue: rawType) else { return .ignored }

        // Borrow native-endian bytes only for this callback. Alignment is unspecified.
        func read<T: FixedWidthInteger & BitwiseCopyable>(_ field: T.Type, at offset: Int = 0) -> T? {
            let size = MemoryLayout<T>.size
            guard let data, offset >= 0, length >= size, offset <= length - size else { return nil }
            return data.loadUnaligned(fromByteOffset: offset, as: field)
        }

        switch type {
        case .spaceWindowCreated, .spaceWindowDestroyed:
            guard let spaceId = read(UInt64.self), let windowId = read(UInt32.self, at: 8)
            else { return .malformed }
            return .event(type == .spaceWindowCreated
                ? .created(windowId: windowId, spaceId: spaceId)
                : .destroyed(windowId: windowId, spaceId: spaceId))

        case .windowClosed:
            guard let windowId = read(UInt32.self) else { return .malformed }
            return .event(.closed(windowId: windowId))

        case .windowMoved, .windowResized:
            guard let windowId = read(UInt32.self) else { return .malformed }
            return .event(.frameChanged(windowId: windowId))

        case .frontmostApplicationChanged:
            guard let pid = read(Int32.self) else { return .malformed }
            return .event(.frontAppChanged(pid: pid))

        case .windowTitleChanged:
            guard let windowId = read(UInt32.self) else { return .malformed }
            return .event(.titleChanged(windowId: windowId))

        case .all:
            return .ignored
        }
    }
}

func handleRawEvent(
    eventType: UInt32,
    data: UnsafeRawPointer?,
    length: Int
) {
    guard case let .event(event) = DecodedSkyLightEvent.decode(eventType, data: data, length: length)
    else { return }
    if case let .frontAppChanged(pid) = event {
        FocusLog.emit(source: .skylightFrontmost, pid: pid)
    }
    let observer = SkyLightEventObserver.shared
    guard observer.enqueue(event) else { return }
    let runLoop = CFRunLoopGetMain()
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
        MainActor.assumeIsolated { observer.drain() }
    }
    CFRunLoopWakeUp(runLoop)
}
