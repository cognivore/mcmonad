import Foundation
@testable import MCWindowServer
import Testing

enum LocalListenerChecks {
    @Test static func peersMustBeLocalSocketsForThisUser() throws {
        let pipe = Pipe()
        #expect(!LocalListener.sameUser(pipe.fileHandleForReading.fileDescriptor))
        #expect(!LocalListener.sameUser(-1))

        var ends: [Int32] = [-1, -1]
        let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
        try #require(result == 0, "Could not create local sockets to verify peer credentials (errno \(errno)).")
        defer { ends.forEach { close($0) } }
        #expect(LocalListener.sameUser(ends[0]))
    }

    @Test static func listenerProtectsItsPathAndRefusesTruncation() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("mc-\(UUID().uuidString.prefix(8))")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sentinel")
        let marker = Data("unrelated file".utf8)
        try marker.write(to: file)
        #expect(throws: LocalListener.Failure.occupied) { try LocalListener(path: file.path, backlog: 1) }
        #expect(try Data(contentsOf: file) == marker)

        let prefix = directory.path + "/"
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let space = capacity - prefix.utf8.count - 1
        try #require(space > 0, "The scratch directory leaves no room for a UNIX socket filename.")
        let path = prefix + String(repeating: "q", count: space)
        for _ in 0..<2 {
            let listener = try LocalListener(path: path, backlog: 1)
            try withExtendedLifetime(listener) {
                let attrs = try manager.attributesOfItem(atPath: path)
                #expect(attrs[.type] as? FileAttributeType == .typeSocket)
                #expect(attrs[.posixPermissions] as? Int == 0o600)
                let inode = try #require(attrs[.systemFileNumber] as? UInt64)
                for invalid in [path + "x", prefix + "test\0sock"] {
                    #expect(throws: LocalListener.Failure.path(length: invalid.utf8.count, capacity: capacity)) {
                        try LocalListener(path: invalid, backlog: 1)
                    }
                }
                let after = try manager.attributesOfItem(atPath: path)
                #expect(after[.systemFileNumber] as? UInt64 == inode)
            }
        }
    }
}
