import Foundation
import MCProcess
import os
import Testing

enum HelperChecks {
    @Test static func bothPipeDirectionsCanExceedOneBuffer() async throws {
        let prompt = Data(repeating: 65, count: 800_000)
        let result = try await Helper("/bin/cat", [], input: prompt).run(timeout: 5)
        #expect(result.status == .exited(0))
        #expect(result.stdout == prompt)
        #expect(result.stderr.isEmpty)
    }

    @Test static func anEmptyInputClosesAndAnEarlyExitCannotSignalTheHost() async throws {
        let empty = try await Helper("/bin/cat", [], input: Data()).run(timeout: 3)
        #expect(empty.status == .exited(0) && empty.stdout.isEmpty)
        let stopped = try await Helper("/usr/bin/false", [], input: Data(repeating: 0, count: 2_000_000)).run(timeout: 3)
        #expect(stopped.status == .exited(1))
    }

    @Test static func noStandardErrorUnlessTheCallerOwnsIt() async throws {
        let marker = "/nonexistent/mcmonad-helper-test"
        let closed = try await Helper("/bin/cat", [marker]).run(timeout: 3)
        #expect(closed.status != .exited(0) && closed.stderr.isEmpty)
        let open = try await Helper("/bin/cat", [marker], diagnostics: true).run(timeout: 3)
        #expect(open.status != .exited(0) && String(decoding: open.stderr, as: UTF8.self).contains(marker))
        do {
            _ = try await Helper(marker, ["private"]).run(timeout: 3)
            Issue.record("A missing program appeared to run.")
        } catch {
            guard case .launch(let code) = error else {
                Issue.record("The missing command did not report a launch failure.")
                return
            }
            #expect(code == ENOENT)
            #expect(!error.localizedDescription.contains(marker))
        }
    }

    @Test static func completeLinesArriveOnceInOrder() async throws {
        let first = Data(repeating: 120, count: 65535)
        let bytes = first + Data("\n\nlast\npartial".utf8)
        let reply = try await Helper("/bin/cat", [], input: bytes).perform(3, permits: { true }, state: [Data]()) {
            seen, line -> [Data]? in
            seen.append(line)
            return seen.count == 3 ? seen : nil
        }
        guard case .answered(let lines) = reply else {
            Issue.record("The helper's last complete line was lost.")
            return
        }
        #expect(lines == [first, Data(), Data("last".utf8)])
    }

    @Test static func unterminatedLineIsDeliveredOnceAtEOF() async throws {
        let reply = try await Helper("/bin/cat", [], input: Data("a\nb".utf8)).perform(3, permits: { true }, state: [Data]()) {
            seen, line -> [Data]? in
            seen.append(line)
            return seen.count == 2 ? seen : nil
        }
        guard case .answered(let lines) = reply else {
            Issue.record("The last line was lost without a final newline.")
            return
        }
        #expect(lines == [Data("a".utf8), Data("b".utf8)])
    }

    @Test static func aNoisyHelperDoesNotSpendTheReplyBudgetOnDiagnostics() async throws {
        let paths = (0..<2000).map { "/nonexistent/mcmonad-test-\($0)" }
        let exit = try await Helper("/bin/cat", paths, diagnostics: true, limit: 32).run(timeout: 5)
        #expect(exit.status == .exited(1) && exit.stdout.isEmpty)
        #expect(exit.stderr.count == 65536)
        #expect(String(decoding: exit.stderr, as: UTF8.self).contains("mcmonad-test-1999"))
    }

    @Test static func expiredAndInvalidBudgetsNeverLaunch() async throws {
        for timeout: TimeInterval in [0, -1, .nan, .infinity] {
            await #expect(throws: Helper.Failure.expired) {
                _ = try await Helper("/nonexistent/must-not-start", []).run(timeout: timeout)
            }
        }
        await #expect(throws: Helper.Failure.launch(EINVAL)) {
            _ = try await Helper("/bin/cat", ["name\0other"]).run(timeout: 1)
        }
    }

    @Test static func repeatedLaunchFailuresReleaseTheirPipes() async throws {
        func pipes() -> Int {
            (0..<512).reduce(0) { count, fd in
                var info = stat()
                return fstat(Int32(fd), &info) == 0 && info.st_mode & S_IFMT == S_IFIFO ? count + 1 : count
            }
        }

        let initial = pipes()
        let child = Helper("/nonexistent/mcmonad-command", [], input: Data([65]), diagnostics: true)
        for _ in 0..<80 {
            do {
                _ = try await child.run(timeout: 3)
                Issue.record("The missing command ran.")
                return
            } catch {
                guard case .launch = error else {
                    Issue.record("Expected an unavailable command, got \(error).")
                    return
                }
            }
        }
        // Other concurrent suites also launch processes. Allow them 32
        // new pipe pairs. A retained exit handler leaks all 80 pairs.
        #expect(pipes() <= initial + 64)
    }

    @Test static func revocationInterruptsAPartialWrite() async throws {
        let admissions = OSAllocatedUnfairLock(initialState: 0)
        let child = Helper("/bin/cat", [], input: Data(repeating: 65, count: 2_000_000))
        await #expect(throws: Helper.Failure.cancelled) {
            _ = try await child.perform(3, permits: {
                admissions.withLock { n in
                    n += 1
                    return n <= 2 // admit launch and the first write only
                }
            }, state: ()) { _, _ -> String? in nil }
        }
        #expect(admissions.withLock { $0 } == 3)
    }

    @Test static func slowAndUnboundedProgramsCannotHoldTheCaller() async throws {
        await #expect(throws: Helper.Failure.expired) {
            _ = try await Helper("/bin/sleep", ["10"]).run(timeout: 0.05)
        }
        await #expect(throws: Helper.Failure.tooLarge(1024)) {
            _ = try await Helper("/usr/bin/yes", [], limit: 1024).run(timeout: 5)
        }
        await #expect(throws: Helper.Failure.cancelled) {
            _ = try await Helper("/nonexistent/must-not-start", []).perform(2, permits: { false }, state: ()) {
                _, _ -> String? in nil
            }
        }
        let task = Task { try await Helper("/bin/sleep", ["10"]).run(timeout: 5) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled wait reached normal completion.")
        } catch {
            #expect(error as? Helper.Failure == .cancelled)
        }
    }
}
