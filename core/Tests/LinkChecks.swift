// Run by the Nix package checkPhase.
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

        func notice(_ from: String?, _ to: String?) -> String {
            linkNoticeText(site: WebLink("https://example.com/blah?example=boop")!.url.host!,
                           from: from, to: to, browser: "LibreWolf")
        }
        precondition(notice("w", "n") == "example.com (w) -> n")
        precondition(notice(nil, "n") == "example.com -> n")
        precondition(notice("w", nil) == "example.com (w) -> LibreWolf")

        func echo(_ pid: Int32, borrowing: Bool, settling: Bool, front: Int32?) -> Bool {
            isDeliveryEcho(reported: pid, browser: 7, borrowing: borrowing, settling: settling, frontmost: front)
        }
        precondition(echo(7, borrowing: true, settling: true, front: 7))
        precondition(echo(7, borrowing: false, settling: true, front: 3))
        // The user went to the browser, or somewhere else.
        precondition(!echo(7, borrowing: false, settling: true, front: 7))
        precondition(!echo(3, borrowing: true, settling: true, front: 7))
        precondition(!echo(7, borrowing: false, settling: false, front: 3))
        try checkControl()
        print("Link and workspace-control checks passed")
    }

    static func checkControl() throws {
        var ends: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        defer { ends.forEach { close($0) } }
        let control = WorkspaceControl()
        func error(_ data: Data) -> String? {
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        }
        let request = Data(#"["v1","shift","11","101","1","o8"]"#.utf8)
        for invalid in [Data(#"{"senderPids":[41],"from":"fake"}"#.utf8),
                        Data(#"["v1","view",42]"#.utf8), Data(repeating: 65, count: 4097)] {
            let result = control.query(invalid, fd: ends[0]) { _ in preconditionFailure("Invalid request reached the brain") }
            precondition(error(result) == "InvalidRequest")
        }
        let denied = control.query(request, fd: -1) { _ in preconditionFailure("Unverified caller reached the brain") }
        precondition(error(denied) == "UnverifiedPeer")

        var expired: UUID?
        let late = control.query(request, fd: ends[0], timeout: .milliseconds(0)) {
            guard case .workspaceRequest(let id, _, _, _) = $0 else { preconditionFailure("Wrong event") }
            expired = id
        }
        precondition(error(late) == "Unconfirmed")
        let reply = #"{"version":1,"ok":true}"#
        let result = control.query(request, fd: ends[0]) { event in
            guard case .workspaceRequest(let id, _, let pids, let args) = event else { preconditionFailure("Wrong event") }
            precondition(args == ["v1", "shift", "11", "101", "1", "o8"])
            precondition(pids.first == getpid())
            precondition(control.deliver(expired!, reply: reply, from: "x", workspace: "fake") == nil)
            let notice = control.deliver(id, reply: reply, from: "w", workspace: "o8")
            precondition(notice?.hasSuffix(" (w) -> o8") == true && notice?.contains("/") == false)
            precondition(control.deliver(id, reply: reply, from: "x", workspace: "fake") == nil)
        }
        precondition(result == Data(reply.utf8))
        let requestID = UUID()
        let wire = try JSONEncoder().encode(IPCEvent.workspaceRequest(id: requestID, issued: 12, senderPids: [19], args: ["v1", "status"]))
        let fields = try JSONSerialization.jsonObject(with: wire) as? [String: Any]
        precondition(fields?["event"] as? String == "workspace-request")
        precondition(fields?["senderPids"] as? [Int] == [19])
        precondition(fields?["args"] as? [String] == ["v1", "status"])
        let response = Data(#"{"cmd":"workspace-reply","id":"\#(requestID.uuidString)","reply":"{}","from":null,"workspace":"o8"}"#.utf8)
        guard case .workspaceReply(let id, let payload, nil, "o8") = try JSONDecoder().decode(IPCCommand.self, from: response)
        else { preconditionFailure("The control reply lost its notice or correlation id") }
        precondition(id == requestID && payload == "{}")
    }
}
