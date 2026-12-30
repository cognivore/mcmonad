import AppKit
import MCLinkWire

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
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    // The core answers at once or gives the link up; never wait for long.
    var limit = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(LinkPaths.socket.utf8)
    guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0,
          var line = try? JSONEncoder().encode(OpenLinkRequest(link: link, senderPids: senderPids))
    else { return false }
    line.append(0x0A)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard (try? handle.write(contentsOf: line)) != nil else { return false }
    var answer = Data()
    var buffer = [UInt8](repeating: 0, count: 256)
    while !answer.contains(0x0A), answer.count < 4096 {
        let n = read(fd, &buffer, buffer.count)
        guard n > 0 else { return false }
        answer.append(contentsOf: buffer[0..<n])
    }
    return (try? JSONDecoder().decode(OpenLinkResponse.self, from: answer))?.accepted ?? false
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
