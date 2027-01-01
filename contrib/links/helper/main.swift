import AppKit
import MCLinkWire
import MCLocalSocket

/// mcmonad's default browser: it takes the links other programs open, finds
/// out who opened them, and passes both to mcmonad-core. It is a process of
/// its own, without a Dock icon or windows, because macOS brings a program it
/// opens a link with to the front, and because a program that opens a link
/// is often gone moments later: something has to be waiting to look.
///
///   mcmonad-links                 run as the default browser
///   mcmonad-links open <link>...  open links on behalf of the caller, which
///                                 is still there to be traced

/// Hand a link to mcmonad-core. False when it is not there, or not routing.
func route(_ link: WebLink, senderPids: [Int32]) -> Bool {
    do {
        let deadline = DispatchTime.now() + .seconds(3)
        let stream = try LocalStream(connectingTo: LinkPaths.socket, by: deadline)
        var line = try JSONEncoder().encode(OpenLinkRequest(link: link, senderPids: senderPids))
        line.append(0x0A)
        try stream.write(line, by: deadline)
        // Give the server its full offer interval after the request
        // is on the wire, even if a large URL took time to send.
        guard let answer = try stream.firstLine(limit: 4096, by: .now() + .seconds(3)) else { return false }
        return try JSONDecoder().decode(OpenLinkResponse.self, from: answer).accepted
    } catch {
        // The caller falls back to the configured browser. Never log the URL.
        return false
    }
}

/// Without mcmonad-core a link opens as it would without mcmonad.
@MainActor
func openDirectly(_ link: WebLink, then done: @escaping @MainActor (Bool) -> Void) {
    guard let id = try? String(contentsOf: LinkPaths.browser, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
          let browser = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    else {
        FileHandle.standardError.write(Data("mcmonad-links: no browser is configured, so the link was not opened; set linkBrowsers in mcmonad.hs\n".utf8))
        return done(false)
    }
    NSWorkspace.shared.open([link.url], withApplicationAt: browser,
                            configuration: NSWorkspace.OpenConfiguration()) { _, error in
        let opened = error == nil
        Task { @MainActor in done(opened) }
    }
}

@MainActor
final class Receiver: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(open(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func open(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        // First of all, while the sender may still be there.
        let sender = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        let pids = sender.map { ancestry(of: $0) } ?? []
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let link = WebLink(text) else { return }
        Task.detached {
            if route(link, senderPids: pids) { return }
            await MainActor.run { openDirectly(link) { if !$0 { NSSound.beep() } } }
        }
    }
}

let arguments = CommandLine.arguments.dropFirst()
if arguments.first == "open" {
    let texts = Array(arguments.dropFirst())
    let links = texts.compactMap { WebLink($0) }
    guard !links.isEmpty, links.count == texts.count else {
        FileHandle.standardError.write(Data("usage: mcmonad-links open <http or https link>...\n".utf8))
        exit(64)
    }
    let pids = ancestry(of: getppid())
    let left = links.filter { !route($0, senderPids: pids) }
    if left.isEmpty { exit(0) }
    // macOS's own `open`, exactly as if mcmonad were not in the way.
    let argv = ["/usr/bin/open"] + left.map(\.url.absoluteString)
    var pointers: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    execv(argv[0], &pointers)
    perror("mcmonad-links: /usr/bin/open")
    exit(71)
}

let app = NSApplication.shared
let receiver = Receiver()
app.delegate = receiver
app.run()
