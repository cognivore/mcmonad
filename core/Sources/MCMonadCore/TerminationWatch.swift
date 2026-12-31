import Foundation
import MCLog

// LaunchServices owns the process, so getppid() cannot tell us whether
// the supervisor that requested this launch has already gone away.
struct Supervisor: Sendable {
    let pid: pid_t
    let launch: UInt64

    init?(_ text: String) {
        guard text.utf8.count <= 31,
              let colon = text.firstIndex(of: ":"),
              let pid = pid_t(text[..<colon]), pid > 1,
              let launch = UInt64(text[text.index(after: colon)...]),
              launch > 0, launch <= mach_absolute_time(), text == "\(pid):\(launch)"
        else { return nil }
        self.pid = pid
        self.launch = launch
    }

    // This token can only retire our own core. It never authorises a
    // signal to the process named by the environment.
    enum Loss: Equatable {
        case ended, unavailable(Int32)
    }

    var loss: Loss? {
        var info = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard status == 0 else {
            let code = errno
            return code == ESRCH ? .ended : .unavailable(code)
        }
        return (1...launch).contains(info.ri_proc_start_abstime) ? nil : .ended
    }

    func watch(_ retire: @escaping @Sendable (Loss) -> Void) -> DispatchSourceProcess {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { retire(.ended) }
        // Close the race between validating the owner and subscribing to
        // its exit. A recycled pid must never keep an old instance alive.
        source.setRegistrationHandler {
            if let reason = loss { retire(reason) }
        }
        source.resume()
        return source
    }
}

/// Runs `cleanup` on the main queue when the process is asked to stop
/// (SIGTERM from launchd or `kill`, SIGINT from a terminal), then exits.
/// SIGKILL cannot be observed, so a hard kill still skips it.
///
/// The signals are delivered through dispatch sources, not a `signal()`
/// handler: a handler runs on whatever the interrupted thread was doing,
/// where allocating (as starting a Task does) can deadlock inside malloc
/// and leave the daemon neither running nor exited.
@MainActor
final class TerminationWatch {
    private var sources: [any DispatchSourceProtocol] = []

    init(cleanup: @escaping @MainActor () -> Void) {
        let stop: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                cleanup()
                exit(0)
            }
        }
        if let value = ProcessInfo.processInfo.environment["MCMONAD_SUPERVISOR"] {
            guard let owner = Supervisor(value) else {
                logStderr("The core could not confirm its launcher's lifetime. Stopping before managing windows. Reopen McMonad.\n")
                exit(78)
            }
            let retire: @Sendable (Supervisor.Loss) -> Void = { reason in
                if case .unavailable(let code) = reason {
                    logStderr("Could not verify the launcher's start time (errno=\(code)). Stopping this core. Reopen McMonad.\n")
                } else {
                    logStderr("The launcher exited. Restoring parked windows and stopping its core.\n")
                }
                stop()
            }
            if let reason = owner.loss { retire(reason) }
            sources.append(owner.watch(retire))
        }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)   // hand the signal to the dispatch source
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler(handler: stop)
            source.resume()
            sources.append(source)
        }
    }
}
