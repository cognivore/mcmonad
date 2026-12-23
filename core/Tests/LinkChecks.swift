// Compiled with LinkRequest.swift and LinkNoticeText.swift and run by the Nix
// package checkPhase.
import Foundation

@main
enum LinkChecks {
    static func main() throws {
        // Web links only, as they came.
        precondition(WebLink("https://example.org/a?b=c#d")?.url.absoluteString == "https://example.org/a?b=c#d")
        precondition(WebLink("HTTP://example.org") != nil)
        for bad in ["", "example.org", "file:///etc/passwd", "javascript:alert(1)", "https://", "-a",
                    "https://example.org/" + String(repeating: "x", count: WebLink.maxLength)] {
            precondition(WebLink(bad) == nil, "accepted \(bad.prefix(40))")
        }

        // open ← zsh ← claude ← zsh ← login ← terminal ← launchd.
        let parents: [pid_t: pid_t] = [90: 80, 80: 70, 70: 60, 60: 1]
        precondition(ancestry(of: 90) { parents[$0] } == [90, 80, 70, 60])
        precondition(ancestry(of: 5) { parents[$0] } == [])
        precondition(ancestry(of: 2) { [2: 3, 3: 2][$0] } == [2, 3])
        precondition(ancestry(of: getpid()).starts(with: [getpid(), getppid()]))

        // The line both ends agree on.
        let request = OpenLinkRequest(link: WebLink("https://example.org/")!, senderPids: [90, 80])
        let line = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(OpenLinkRequest.self, from: line)
        precondition(decoded == request)
        precondition(!line.contains(0x0A))

        precondition(linkNoticeText(from: "m", to: "p1", browser: "LibreWolf")
            == "Worker on workspace m opened LibreWolf on workspace p1")
        precondition(linkNoticeText(from: nil, to: "p1", browser: "LibreWolf")
            == "A background command opened LibreWolf on workspace p1")
        precondition(linkNoticeText(from: "m", to: nil, browser: "LibreWolf")
            == "Worker on workspace m opened a link in LibreWolf")

        func echo(_ pid: Int32, borrowing: Bool, settling: Bool, front: Int32?) -> Bool {
            isDeliveryEcho(reported: pid, browser: 7, borrowing: borrowing, settling: settling, frontmost: front)
        }
        precondition(echo(7, borrowing: true, settling: true, front: 7))
        precondition(echo(7, borrowing: false, settling: true, front: 3))
        // The user went to the browser, or somewhere else.
        precondition(!echo(7, borrowing: false, settling: true, front: 7))
        precondition(!echo(3, borrowing: true, settling: true, front: 7))
        precondition(!echo(7, borrowing: false, settling: false, front: 3))
        print("Link checks passed")
    }
}
