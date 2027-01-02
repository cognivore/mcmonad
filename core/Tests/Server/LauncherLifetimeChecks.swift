import Foundation
@testable import MCWindowServer
import Testing

enum LauncherLifetimeChecks {
    @Test static func staleOrReusedPidsCannotKeepTheCoreAlive() throws {
        for invalid in ["", "0:1", "+2:1", "02:01", "-1:3", "1:7", "4:", "4:0", "4:1:2",
                        "5:18446744073709551615", "8000000000:1"] {
            #expect(Supervisor(invalid) == nil)
        }
        let active = try #require(Supervisor("\(getpid()):\(mach_absolute_time())"))
        #expect(active.loss == nil)
        let reused = try #require(Supervisor("\(getpid()):1"))
        #expect(reused.loss == .ended)
    }

    @Test static func observeTheLauncherExitingDuringAndAfterStartup() async throws {
        for early in [true, false] {
            let child = Process()
            let input = Pipe()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/tee")
            child.standardInput = input
            let (exits, exited) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
            child.terminationHandler = { process in
                exited.yield(process.terminationStatus)
                exited.finish()
            }
            defer {
                child.terminationHandler = nil
                try? input.fileHandleForWriting.close()
            }
            try child.run()
            let owner = try #require(Supervisor("\(child.processIdentifier):\(mach_absolute_time())"))
            try #require(owner.loss == nil)
            let (events, writer) = AsyncStream<Supervisor.Loss>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let limit = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                exited.finish()
                writer.finish()
            }
            defer { limit.cancel() }

            // waitUntilExit can block a cooperative thread in a nested
            // run loop even after the child has been reaped.
            func exitLauncher() async throws {
                try input.fileHandleForWriting.close()
                var status = exits.makeAsyncIterator()
                try #require(await status.next() == 0, "The launcher fixture did not report a clean exit in three seconds.")
            }

            if early { try await exitLauncher() }
            let watch = owner.watch { writer.yield($0) }
            defer { watch.cancel() }
            if !early { try await exitLauncher() }
            var iterator = events.makeAsyncIterator()
            #expect(await iterator.next() == .ended, "An exit at either side of registration must retire this core.")
            #expect(owner.loss == .ended)
        }
    }
}
