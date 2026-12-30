import Foundation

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
    private var sources: [DispatchSourceSignal] = []

    init(cleanup: @escaping @MainActor () -> Void) {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)   // hand the signal to the dispatch source
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    cleanup()
                    exit(0)
                }
            }
            source.resume()
            sources.append(source)
        }
    }
}
