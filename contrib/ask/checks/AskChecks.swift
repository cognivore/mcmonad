// AI-assisted update (history manifold, SDK/API route checks; Codex first,
// Claude as fallback): model claude-opus-5-5; reasoning effort unavailable
// (not exposed by the harness).

@testable import MCAsk
@testable import MCWindowModel
import Foundation
import Testing

private extension WhereIs {
    static func parseLine(_ line: String, known: Set<UInt32>) -> Ask.StreamItem {
        let request = Ask.Request(scope: .whereIs(known), prompt: "")
        var reader = request.reader(for: .claude)
        return reader.read(line).item
    }
}

enum AskChecks {
    // MARK: WhereIs

    @Test static func checkWhereIsQuery() {
        precondition(WhereIsQuery("where is my deploy terminal?")?.question == "my deploy terminal")
        precondition(WhereIsQuery("Where's the PR review")?.question == "the PR review")
        precondition(WhereIsQuery("WHERE ARE the cat videos!")?.question == "the cat videos")
        precondition(WhereIsQuery("where did I put the invoice")?.question == "the invoice")
        for text in ["where is", "where is ?", "whereabouts", "scr", "timer 5 where is x", ""] {
            precondition(WhereIsQuery(text) == nil, text)
        }
        precondition(WhereIsQuery("where is the deploy notes")!.terms == ["deploy", "notes"])
    }

    @Test static func checkManifold() {
        func w(_ id: UInt32, _ app: String, _ title: String, focused: Bool = false) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: 1, appName: app, title: title, bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: focused, isFloating: false)
        }
        let snap = OverlaySnapshot(
            debugOverlays: false,
            screens: [
                OverlayScreenEntry(screenId: 0, frame: .zero, workspaceTag: "3", isActive: true,
                                   windows: [w(7, "Ghostty", "deploy notes", focused: true)]),
                OverlayScreenEntry(screenId: 1, frame: .zero, workspaceTag: "2", isActive: false, windows: []),
            ],
            hiddenWorkspaces: [
                OverlayHiddenWorkspace(tag: "o5", windows: [w(9, "Chrome", "cats"), w(11, "?", "")]),
                OverlayHiddenWorkspace(tag: "z", windows: []),
            ],
            ignoredWindows: []
        )
        let m = Ask.manifold(question: "Where is: the deploy", snapshot: snap,
                             text: { $0 == 9 ? "a  b\nc" : nil }, budget: 30, perWindow: 100)
        precondition(m.windowIds == [7, 9, 11] && m.tags == ["3", "o5"])
        precondition(m.currentWorkspace == "3")
        precondition(m.workspaces.map(\.tag) == ["3", "o5"], "\(m.workspaces.map(\.tag))")
        precondition(m.workspaces[0].onScreen && !m.workspaces[1].onScreen)
        precondition(m.workspaces[0].windows == [Ask.ManifoldWindow(id: 7, app: "Ghostty", title: "deploy notes", focused: true, text: nil,
                                                                     earlier: nil, lastActive: nil, activeMinutes: nil)])
        // Budget 30 over 3 windows → 10 chars per window.
        precondition(m.workspaces[1].windows[0].text == "a b c")
        precondition(m.workspaces[1].windows[1].text == nil)
        let some = Ask.manifold(question: "q", snapshot: snap, text: { _ in nil }, only: ["o5"])
        precondition(some.workspaces.map(\.tag) == ["o5"] && some.currentWorkspace == "3")
        let big = Ask.manifold(question: "q", snapshot: snap,
                               text: { _ in String(repeating: "t", count: 50) }, budget: 30, perWindow: 100)
        precondition(big.workspaces[0].windows[0].text == String(repeating: "t", count: 10) + "…")
        let prompt = Ask.prompt(for: m)
        precondition(prompt.hasPrefix("Where is: the deploy\n\nManifold:\n{\"current_workspace\":\"3\""), prompt)
        precondition(prompt.contains("\"on_screen\":true"))
        let request = WhereIs.request(for: m)
        let claude = Ask.arguments(for: request)
        precondition(request.prompt == prompt && request.contract.kind == .whereIs && claude.contains(WhereIs.schemaJSON))
        for flag in ["--no-session-persistence", "--json-schema", "--strict-mcp-config", "--setting-sources"] {
            precondition(claude.contains(flag), flag)
        }
        precondition(claude.contains(WhereIs.systemPrompt) && !claude.contains(prompt))
        let tools = claude.firstIndex(of: "--tools")!, mode = claude.firstIndex(of: "--permission-mode")!
        precondition(claude[tools + 1] == "" && claude[mode + 1] == "dontAsk")
        // A laptop-pool profile's turn ceiling; no dollar one on a subscription.
        let turns = claude.firstIndex(of: "--max-turns")!
        precondition(claude[turns + 1] == "4" && !claude.contains("--max-budget-usd"))
        let model = claude.firstIndex(of: "--model")!
        precondition(claude[model + 1] == "claude-fable-5-1" && claude[model + 3] == "low")
        precondition(WhereIs.systemPrompt.contains("snippets") && WhereIs.systemPrompt.contains("Reconstruct"))
        // Codex first, Claude when Codex gives no usable answer.
        precondition(Ask.Engine.allCases == [.codex, .claude])
        precondition(Ask.Engine.codex.model == "gpt-6-astra" && Ask.Engine.codex.effort == "medium")
        precondition(Ask.CLI(inherited: ["PATH": "/usr/bin:/opt/homebrew/bin"], home: "/h", user: "u").candidates(.claude)
                     == ["/h/.local/bin/claude", "/h/.nix-profile/bin/claude", "/etc/profiles/per-user/u/bin/claude",
                         "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/usr/bin/claude"])
        precondition(Ask.CLI(inherited: [:], home: "/h", user: "u").candidates(.codex).first == "/h/.local/bin/codex")
    }

    @Test static func checkHistoryManifold() {
        func w(_ id: UInt32, _ app: String, _ title: String) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: 1, appName: app, title: title, bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: id == 7, isFloating: false)
        }
        let snap = OverlaySnapshot(debugOverlays: false,
                                   screens: [OverlayScreenEntry(screenId: 0, frame: .zero, workspaceTag: "3", isActive: true,
                                                                windows: [w(7, "Ghostty", "zsh"), w(8, "Chrome", "mail@example.com")])],
                                   hiddenWorkspaces: [], ignoredWindows: [])
        let closed = [Ask.ManifoldClosedWindow(id: 40, app: "Preview", title: "invoice.pdf", workspace: "o2",
                                               closedAt: "14:20", earlier: ["14:02 Invoice 2026-11 ACME"]),
                      Ask.ManifoldClosedWindow(id: 8, app: "Chrome", title: "stale", workspace: nil, closedAt: "x", earlier: [])]
        let m = Ask.manifold(question: "where is the @invoice", snapshot: snap, text: { _ in nil },
                             history: .init(windows: [
                                7: .init(earlier: ["13:02 cargo build", "13:05 title: deploy"],
                                         lastActive: "13:06", activeMinutes: 12)
                             ], closed: closed))
        let ghostty = m.workspaces[0].windows[0]
        precondition(ghostty.earlier == ["13:02 cargo build", "13:05 title: deploy"] && ghostty.lastActive == "13:06"
                     && ghostty.activeMinutes == 12)
        precondition(m.workspaces[0].windows[1].earlier == nil && m.workspaces[0].windows[1].lastActive == nil)
        // A window still open is not also "closed"; closed ids may be answered.
        precondition(m.closedIds == [40] && m.windowIds == [7, 8])
        let json = Ask.prompt(for: m)
        // The entire prompt, including every wire key, the @ escape and omitted
        // optionals, must survive the handoff from the index to both providers.
        let expected = "where is the ＠invoice\n\nManifold:\n"
            + #"{"closed_windows":[{"app":"Preview","closed_at":"14:20","#
            + #""earlier":["14:02 Invoice 2026-11 ACME"],"id":40,"title":"invoice.pdf","workspace":"o2"}],"#
            + #""current_workspace":"3","question":"where is the \u0040invoice","workspaces":[{"#
            + #""on_screen":true,"tag":"3","windows":[{"active_minutes":12,"app":"Ghostty","#
            + #""earlier":["13:02 cargo build","13:05 title: deploy"],"focused":true,"id":7,"#
            + #""last_active":"13:06","title":"zsh"},{"app":"Chrome","focused":false,"id":8,"#
            + #""title":"mail\u0040example.com"}]}]}"#
        #expect(json.utf8.elementsEqual(expected.utf8))
        precondition(json.contains("\"closed_windows\"") && json.contains("\"last_active\":\"13:06\"")
                     && json.contains("\"active_minutes\":12"))
        // No "@" reaches the CLI, which would read "@path" as a file to attach.
        precondition(!json.contains("@") && json.contains("mail\\u0040example.com") && json.hasPrefix("where is the ＠invoice"), json)
        let decoded = try! JSONSerialization.jsonObject(with: Data(json.components(separatedBy: "Manifold:\n")[1].utf8)) as! [String: Any]
        let windows = ((decoded["workspaces"] as! [[String: Any]])[0]["windows"] as! [[String: Any]])
        precondition(windows[1]["title"] as? String == "mail@example.com", "the escape is JSON's own")
        let request = WhereIs.request(for: m)
        var reader = request.reader(for: .claude)
        let answered = reader.read(#"{"type":"result","is_error":false,"structured_output":{"matches":[{"id":40,"reason":"closed pdf"},{"id":7,"reason":"build"},{"id":99,"reason":"?"}]}}"#).item
        precondition(answered == .final(.answered(.windows(matches: [.init(windowId: 40, reason: "closed pdf"),
                                                                     .init(windowId: 7, reason: "build")],
                                                           droppedUnknownIds: 1))))
        // Without history the manifold is what it was.
        let plain = Ask.manifold(question: "q", snapshot: snap, text: { _ in nil })
        precondition(plain.closedWindows == nil && !Ask.prompt(for: plain).contains("closed_windows"))
    }

    @Test static func checkSettingsBoundary() {
        func parse(_ json: String) -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem> {
            ClaudeAccess.parse(Data(json.utf8))
        }
        let defaults = ClaudeAccess.Settings()
        for value in ["24", "24.0", "2.4e1"] {
            #expect(parse(#"{"retention":{"hours":\#(value)}}"#) == .success(defaults))
        }
        let invalid = [
            #"{"retention":{"hours":1.0000000000000001}}"#,
            #"{"retention":{"hours":167.9999999999999999}}"#,
            #"{"retention":{"hours":null}}"#,
            #"{"sdk":{"oauthTokenFile":"~/config\u0000hidden"}}"#,
            #"{"sdk":{"oauthTokenCommand":["helper","a\u0000b"]}}"#,
            #"{"codex":{"cli":"/user\u0000file"}}"#,
            #"{"sdk":{"cli":"/usr/bin/name\u0000suffix"}}"#,
            #"{"sdk":{"unexpected-private-setting":"anything"}}"#,
            #"{"unexpected-private-setting":{}}"#
        ]
        for json in invalid {
            guard case .failure(let why) = parse(json) else {
                Issue.record("Accepted invalid settings: \(json)")
                continue
            }
            #expect(!why.why.contains("unexpected-private-setting"))
        }
        if case .success = ClaudeAccess.credential(String(repeating: "a", count: 40) + "\0") {
            Issue.record("A token containing a NUL cannot be passed to a child process")
        }
    }

    @Test static func checkClaudeAccess() {
        func parse(_ json: String) -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem> { ClaudeAccess.parse(Data(json.utf8)) }
        precondition(parse("{}") == .success(ClaudeAccess.Settings()))
        precondition(parse(#"{"codex":{},"sdk":{},"retention":{}}"#) == .success(ClaudeAccess.Settings()))
        precondition(parse(#"{"sdk":{"cli":"/x/claude","oauthTokenCommand":["rageveil","show","a/b"]}}"#)
                     == .success(ClaudeAccess.Settings(cli: "/x/claude", oauthToken: .command(["rageveil", "show", "a/b"]))))
        precondition(parse(#"{"sdk":{"oauthTokenFile":"~/.config/t"}}"#) == .success(ClaudeAccess.Settings(oauthToken: .file("~/.config/t"))))
        precondition(parse(#"{"codex":{"cli":"/x/codex"}}"#) == .success(ClaudeAccess.Settings(codexCLI: "/x/codex")))
        precondition(parse(#"{"codex":{"apiKey":"sk-x"}}"#) == .failure(.init("unknown key \"codex.apiKey\"")))
        // There is no API route, so no place for a key.
        for bad in ["[]", #"{"apiKey":"sk-ant-x"}"#, #"{"api":{"keyFile":"~/.config/k"}}"#, #"{"sdk":{"key":"sk-ant-naked"}}"#,
                    #"{"codex":null}"#, #"{"codex":{"cli":null}}"#, #"{"codex":{"cli":"~/bin/codex"}}"#,
                    #"{"codex":{"cli":"codex"}}"#, #"{"codex":{"apiKey":"sk-x"}}"#, #"{"codex":"/x/codex"}"#,
                    #"{"sdk":{"oauthTokenCommand":null,"oauthTokenFile":"/k"}}"#,
                    #"{"sdk":{"oauthTokenCommand":["a"],"oauthTokenFile":"/k"}}"#, #"{"sdk":{"cli":"claude"}}"#,
                    #"{"sdk":{"oauthTokenCommand":[]}}"#, #"{"sdk":{"oauthTokenCommand":[""]}}"#,
                    #"{"sdk":{"oauthTokenFile":"relative"}}"#] {
            guard case .failure = parse(bad) else { preconditionFailure("accepted \(bad)") }
        }
        let token = String(repeating: "t", count: 40)
        precondition(ClaudeAccess.credential(token + "\n") == .success(token))
        precondition(ClaudeAccess.credential("short") != .success("short"))
        precondition(ClaudeAccess.credential("a b" + token) != .success("a b" + token))
        precondition(ClaudeAccess.ownerOnly(0o600) && ClaudeAccess.ownerOnly(0o400) && !ClaudeAccess.ownerOnly(0o640))
        // The CLI child gets an allowlist: a stray API key is not passed on.
        let host = Ask.CLI(inherited: ["ANTHROPIC_API_KEY": "sk-naked", "PATH": "/custom/bin::/custom/bin",
                                       "LANG": "en_GB.UTF-8", "AWS_SECRET_ACCESS_KEY": "x",
                                       "CLAUDE_CODE_OAUTH_TOKEN": "inherited"],
                           home: "/h", user: "u")
        let env = host.claudeEnvironment(token: token)
        precondition(env["ANTHROPIC_API_KEY"] == nil && env["AWS_SECRET_ACCESS_KEY"] == nil)
        precondition(env["CLAUDE_CODE_OAUTH_TOKEN"] == token && env["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1"
                     && env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1" && env["LANG"] == "en_GB.UTF-8" && env["USER"] == "u")
        precondition(env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "16000")
        precondition(env["PATH"]!.hasPrefix("/h/.local/bin:") && env["PATH"]!.hasSuffix(":/custom/bin"))
        #expect(host.helperPath == "/h/.local/bin:/h/.nix-profile/bin:/etc/profiles/per-user/u/bin:"
                + "/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:"
                + "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/custom/bin")
        #expect(host.claudeEnvironment(token: nil)["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(host.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && host.environment["DISABLE_AUTOUPDATER"] == nil)
        // The init line must show a locked-down session.
        for fragment in [#""tools":["Bash"],"mcp_servers":[],"permissionMode":"dontAsk""#,
                         #""tools":[],"mcp_servers":[{"name":"x"}],"permissionMode":"dontAsk""#,
                         #""tools":[],"mcp_servers":[],"permissionMode":"default""#,
                         #""tools":[42],"permissionMode":"dontAsk""#,
                         #""mcp_servers":"unreadable","permissionMode":"dontAsk""#] {
            let message = #"{"type":"system","subtype":"init",\#(fragment)}"#
            guard case .final(.failed) = WhereIs.parseLine(message, known: []) else {
                preconditionFailure("An unverified session must be refused")
            }
        }
        let initLine = #"{"type":"system","subtype":"init","model":"m","tools":["Read"],"mcp_servers":[],"permissionMode":"dontAsk"}"#
        guard case .final(.failed) = WhereIs.parseLine(initLine, known: []) else { preconditionFailure("a session with tools was believed") }
        let goodInit = #"{"type":"system","subtype":"init","model":"m","tools":["StructuredOutput"],"mcp_servers":[],"permissionMode":"dontAsk","apiKeySource":"none"}"#
        precondition(WhereIs.parseLine(goodInit, known: []) == .session("system init model=m key=none"))
    }

    /// The Codex route's arguments, environment and stream, without Codex.
    @Test static func checkCodexAccess() {
        let files = Ask.ContractFiles(schema: "/c/where-is.schema.json", instructions: "/c/where \"is\".md")
        let args = CodexAccess.arguments(files: files, cwd: "/empty")
        precondition(args.first == "exec" && args.last == "-", "the prompt goes on stdin")
        for flag in ["--json", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check"] {
            precondition(args.contains(flag), flag)
        }
        func after(_ flag: String) -> [String] { args.indices.filter { args[$0] == flag }.map { args[$0 + 1] } }
        precondition(after("--model") == ["gpt-6-astra"] && after("--sandbox") == ["read-only"] && after("--cd") == ["/empty"])
        precondition(after("--output-schema") == [files.schema])
        precondition(after("--config").contains(#"model_reasoning_effort="medium""#))
        precondition(after("--config").contains(#"model_instructions_file="/c/where \"is\".md""#), "\(after("--config"))")
        for feature in ["shell_tool", "unified_exec", "code_mode_host", "apps", "plugins", "multi_agent_v2", "memories", "hooks"] {
            precondition(after("--disable").contains(feature), feature)
        }
        for setting in [#"history.persistence="none""#, #"web_search="disabled""#, "include_environment_context=false"] {
            precondition(after("--config").contains(setting), setting)
        }
        // An allowlist: no API key, no other Codex home, no logging switches, no Claude switches.
        let env = Ask.CLI(inherited: ["OPENAI_API_KEY": "sk-naked", "CODEX_HOME": "/elsewhere", "RUST_LOG": "trace",
                                      "PATH": "/custom/bin", "LANG": "en_GB.UTF-8", "TMPDIR": "/t"],
                          home: "/h", user: "u").environment
        precondition(env["OPENAI_API_KEY"] == nil && env["CODEX_HOME"] == nil && env["RUST_LOG"] == nil)
        precondition(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil && env["DISABLE_AUTOUPDATER"] == nil && env["SSL_CERT_FILE"] == nil)
        precondition(env["HOME"] == "/h" && env["LANG"] == "en_GB.UTF-8" && env["TMPDIR"] == "/t" && env["PATH"]!.hasSuffix(":/custom/bin"))
        // The stream: the turn's last agent message is the answer.
        let request = Ask.Request(scope: .whereIs([7]), prompt: "p")
        var reader = request.reader(for: .codex)
        func message(_ text: String) -> String {
            let quoted = String(data: try! JSONSerialization.data(withJSONObject: [text], options: []), encoding: .utf8)!.dropFirst().dropLast()
            return #"{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"# + quoted + "}}"
        }
        let done = #"{"type":"turn.completed","usage":{"input_tokens":9000,"cached_input_tokens":3000,"cache_write_input_tokens":5,"output_tokens":200,"reasoning_output_tokens":80}}"#
        precondition(reader.read(#"{"type":"thread.started","thread_id":"t"}"#).item == .session("codex thread started"))
        guard case .note(let warning) = reader.read(#"{"type":"item.completed","item":{"id":"e","type":"error","message":"Code Mode is unavailable\nmore"}}"#).item,
              warning == "codex: Code Mode is unavailable" else { preconditionFailure("a Codex warning") }
        precondition(reader.read(message("Looking.")).item == .delta("Looking."))
        precondition(reader.read(message(#"{"matches":[{"id":7,"reason":"title"},{"id":99,"reason":"x"}]}"#)).item
                     == .delta(#"{"matches":[{"id":7,"reason":"title"},{"id":99,"reason":"x"}]}"#))
        let end = reader.read(done)
        precondition(end.item == .final(.answered(.windows(matches: [.init(windowId: 7, reason: "title")], droppedUnknownIds: 1))))
        precondition(end.facts == Ask.Facts(detail: "completed", usage: Ask.Usage(input: 6000, output: 200, cacheRead: 3000, cacheWrite: 5)))
        // A tool item ends the run there and then; its answer is refused.
        for tool in ["command_execution", "mcp_tool_call", "collab_tool_call", "web_search", "file_change"] {
            var r = request.reader(for: .codex)
            let started = r.read(#"{"type":"item.started","item":{"id":"x","type":"\#(tool)"}}"#)
            guard case .final(.failed(let why)) = started.item, why.contains(tool), started.facts == nil else {
                preconditionFailure("a \(tool) item was not refused")
            }
        }
        var prose = request.reader(for: .codex)
        _ = prose.read(message("I cannot."))
        guard case .final(.malformed) = prose.read(done).item else { preconditionFailure("prose was believed") }
        var wrongShape = request.reader(for: .codex)
        _ = wrongShape.read(message(#"{"workspaces":[]}"#))
        guard case .final(.malformed) = wrongShape.read(done).item else { preconditionFailure("wrong JSON shape was believed") }
        var emptyAnswer = request.reader(for: .codex)
        _ = emptyAnswer.read(message(#"{"matches":[]}"#))
        precondition(emptyAnswer.read(done).item == .final(.answered(.windows(matches: [], droppedUnknownIds: 0))))
        var empty = request.reader(for: .codex)
        guard case .final(.malformed) = empty.read(done).item else { preconditionFailure("an empty turn") }
        var failed = request.reader(for: .codex)
        let turnFailed = failed.read(#"{"type":"turn.failed","error":{"message":"usage limit"}}"#)
        precondition(turnFailed.item == .final(.failed("usage limit")) && turnFailed.facts == Ask.Facts(detail: "turn-failed"))
        precondition(CodexAccess.toml(#"a"b\c"#) == #""a\"b\\c""#)
        // No CLI answered: every reason, the kind of the last that ran.
        let both = Ask.combined([(.codex, .failed("exit 1")), (.claude, .unavailable("no claude"))])
        precondition(both == .failed("codex: exit 1\n\nclaude: no claude"), "\(both)")
        precondition(Ask.combined([(.codex, .unavailable("a")), (.claude, .unavailable("b"))]) == .unavailable("codex: a\n\nclaude: b"))
        precondition(Ask.combined([(.codex, .malformed("m"))]) == .malformed("m"))
    }

    @Test static func codexAnswersBelongToTheirOwnThread() {
        let start = #"{"type":"thread.started","thread_id":"a"}"#
        let next = #"{"type":"thread.started","thread_id":"b"}"#
        let message = #"{"type":"item.completed","item":{"type":"agent_message","text":"{\"matches\":[]}"}}"#
        let done = #"{"type":"turn.completed","usage":{"input_tokens":7,"output_tokens":2}}"#
        let request = Ask.Request(scope: .whereIs([7]), prompt: "p")
        for prior in [[], [start]] {
            var reader = request.reader(for: .codex)
            for line in prior + [message, next] { _ = reader.read(line) }
            let result = reader.read(done)
            #expect(result.item == .final(.malformed("the turn ended without a message")))
            #expect(result.facts?.usage?.output == 2)
        }
        var fresh = request.reader(for: .codex)
        for line in [start, message, next, message] { _ = fresh.read(line) }
        #expect(fresh.read(done).item == .final(.answered(.windows(matches: [], droppedUnknownIds: 0))))
        #expect(fresh.read(done).item == .final(.malformed("the turn ended without a message")))
    }

    @Test static func onlyExactWindowNumbersSelectMatches() {
        for literal in ["true", "false", "null", "-1", "0.5", "1.5", "4294967296",
                        "1.000000000000000001", "1.0000000000000001", "1e-500",
                        "4294967295.0000001", "18446744073709551617", #""1""#] {
            let frame = #"{"type":"result","structured_output":{"matches":[{"id":\#(literal),"reason":"first"},{"id":1,"reason":"actual"}]}}"#
            let item = WhereIs.parseLine(frame, known: [0, 1, .max])
            #expect(item == .final(.answered(.windows(matches: [.init(windowId: 1, reason: "actual")],
                                                      droppedUnknownIds: 1))), "id=\(literal)")
        }
        for literal in ["1", "1.0", "1e0"] {
            let frame = #"{"type":"result","structured_output":{"matches":[{"id":\#(literal),"reason":"ok"}]}}"#
            #expect(WhereIs.parseLine(frame, known: [1]) == .final(.answered(
                .windows(matches: [.init(windowId: 1, reason: "ok")], droppedUnknownIds: 0))))
        }
    }

    @Test static func usageIsOptionalAndCannotAlterTheAnswer() {
        let request = Ask.Request(scope: .whereIs([]), prompt: "")
        let value = #"{"matches":[]}"#
        for counts in [#""input_tokens":true,"output_tokens":1"#,
                       #""input_tokens":-1,"output_tokens":1"#,
                       #""input_tokens":9223372036854775807,"output_tokens":2"#,
                       #""input_tokens":1,"output_tokens":1.5"#] {
            var claude = request.reader(for: .claude)
            let result = claude.read(#"{"type":"result","subtype":"success","structured_output":\#(value),"usage":{\#(counts)}}"#)
            #expect(result.item == .final(.answered(.windows(matches: [], droppedUnknownIds: 0))))
            #expect(result.facts == Ask.Facts(detail: "success"))
        }
        var codex = request.reader(for: .codex)
        _ = codex.read(#"{"type":"item.completed","item":{"type":"agent_message","text":"{\"matches\":[]}"}}"#)
        let result = codex.read(#"{"type":"turn.completed","usage":{"input_tokens":3,"cached_input_tokens":4,"output_tokens":1}}"#)
        #expect(result.item == .final(.answered(.windows(matches: [], droppedUnknownIds: 0))))
        #expect(result.facts == Ask.Facts(detail: "completed"))
    }

    @Test static func checkStream() {
        let known: Set<UInt32> = [7, 9]
        let delta = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"matches\":["}}}"#
        precondition(WhereIs.parseLine(delta, known: known) == .delta("{\"matches\":["))
        let textDelta = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"hi"}}}"#
        precondition(WhereIs.parseLine(textDelta, known: known) == .delta("hi"))
        // An init line that does not say what the session has is not believed.
        guard case .final(.failed) = WhereIs.parseLine(#"{"type":"system","subtype":"init","model":"m"}"#, known: known) else {
            preconditionFailure("an init line without tools, servers or mode was believed")
        }
        precondition(WhereIs.parseLine(#"{"type":"system","subtype":"status","status":"ok"}"#, known: known) == .note("system status ok"))
        precondition(WhereIs.parseLine(#"{"type":"stream_event","event":{"type":"message_start"}}"#, known: known) == .note("message_start"))
        precondition(WhereIs.parseLine(#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"#, known: known) == .note("rate_limit allowed"))
        precondition(WhereIs.parseLine(#"{"type":"assistant","message":{}}"#, known: known) == .note("assistant message"))
        precondition(WhereIs.parseLine("not json", known: known) == .ignore)
        precondition(WhereIs.parseLine("", known: known) == .ignore)

        let ok = #"{"type":"result","subtype":"success","is_error":false,"result":"…","structured_output":{"matches":[{"id":7,"reason":"title says deploy"},{"id":9,"reason":"cats"},{"id":7,"reason":"dup"},{"id":4242,"reason":"made up"},{"id":-1,"reason":"neg"},{"reason":"no id"}]}}"#
        precondition(WhereIs.parseLine(ok, known: known) == .final(.answered(.windows(
            matches: [.init(windowId: 7, reason: "title says deploy"), .init(windowId: 9, reason: "cats")],
            droppedUnknownIds: 4))))
        // Booleans, fractions and UInt32 overflows are rejected even when 1/7 are known; UInt32.max is valid.
        let strictIds = #"{"type":"result","is_error":false,"structured_output":{"matches":[{"id":true,"reason":"bool"},{"id":7.5,"reason":"float"},{"id":4294967296,"reason":"overflow"},{"id":4294967295,"reason":"max"}]}}"#
        #expect(WhereIs.parseLine(strictIds, known: [1, 7, UInt32.max]) == .final(.answered(.windows(
            matches: [.init(windowId: UInt32.max, reason: "max")], droppedUnknownIds: 3))))
        let empty = #"{"type":"result","is_error":false,"structured_output":{"matches":[]}}"#
        precondition(WhereIs.parseLine(empty, known: known) == .final(.answered(.windows(matches: [], droppedUnknownIds: 0))))
        let missingMatches = #"{"type":"result","is_error":false,"result":"fallback","structured_output":{}}"#
        precondition(WhereIs.parseLine(missingMatches, known: known) == .final(.malformed("fallback")))
        let failed = #"{"type":"result","is_error":true,"result":"Not logged in"}"#
        precondition(WhereIs.parseLine(failed, known: known) == .final(.failed("Not logged in")))
        let malformed = #"{"type":"result","is_error":false,"result":"plain prose"}"#
        precondition(WhereIs.parseLine(malformed, known: known) == .final(.malformed("plain prose")))
        // A session stopped by a ceiling says which, whatever else it printed.
        let turnsOut = #"{"type":"result","subtype":"error_max_turns","is_error":true}"#
        precondition(WhereIs.parseLine(turnsOut, known: known) == .final(.failed("stopped at the limit of 4 turns")))
        let stopped = #"{"type":"result","subtype":"error_during_execution","is_error":false,"structured_output":{"matches":[]}}"#
        precondition(WhereIs.parseLine(stopped, known: known) == .final(.failed("the session failed while running")))
        let shapeless = #"{"type":"result","subtype":"error_max_structured_output_retries","is_error":true}"#
        guard case .final(.malformed) = WhereIs.parseLine(shapeless, known: known) else { preconditionFailure("retries") }
        let odd = #"{"type":"result","subtype":"error_new_kind","is_error":true}"#
        precondition(WhereIs.parseLine(odd, known: known) == .final(.failed("the session ended as error_new_kind")))
    }
}
