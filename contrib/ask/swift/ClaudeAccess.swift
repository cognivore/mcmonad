import Foundation

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).
// AI-assisted update (Claude is the fallback; the settings name Codex's
// CLI too): model claude-opus-5-5; reasoning effort unavailable (not
// exposed by the harness).

/// How a launcher question reaches Claude, and with which login. The pure
/// half: reading the settings, and the locked-down CLI's arguments and
/// environment. The effects are `ClaudeRoutes` and `AskRunner`.
///
/// The fallback route, taken when Codex (`CodexAccess`) gives no usable
/// answer, the way laptop-pool runs its workers: Claude Code headless
/// (`claude -p`, the Agent SDK's engine) on the user's own Claude login.
/// Its child gets an environment allowlist (an `ANTHROPIC_API_KEY` the
/// daemon happens to carry is not passed on), no tools, no MCP servers, no
/// settings, no CLAUDE.md or auto-memory, no session written. Its `init`
/// line is checked for exactly that before any answer is believed. An
/// OAuth token can be named (a command that prints it, or an owner-only
/// file) when the CLI's own login discovery is not enough. There is no
/// Messages API route, Anthropic's or OpenAI's: its tokens cost money the
/// subscriptions cover.
///
/// Settings: `~/.config/mcmonad/claude.json`, read at every question, all
/// of it optional:
///
///     { "codex": { "cli": "/abs/path/codex" },
///       "sdk": { "cli": "/abs/path/claude",
///                "oauthTokenCommand": ["rageveil", "show", "claude.ai/oauth-token"] },
///       "retention": { "receipts": "log", "hours": 24 } }
///
/// (`oauthTokenFile` names an owner-only file instead.) `sdk` is Claude's
/// section; its name predates Codex. Without the file each CLI is looked
/// for in the usual places and uses its own login; a file that is not this shape is an error,
/// never ignored. `retention` is what is kept of questions once they are
/// over (`Ask.Retention`): receipts in memory for `hours` (1 to 168), and
/// with `"log"` also one line each in mcmonad-core.log; `"memory"` keeps
/// them out of the log.
enum ClaudeAccess {
    /// Why a route or a secret is not usable, in words for the transcript.
    /// Never carries a secret's text.
    struct Problem: Error, Equatable, Sendable, CustomStringConvertible {
        let why: String
        init(_ why: String) { self.why = why }
        var description: String { why }
    }

    enum Secret: Equatable, Sendable {
        /// An argv whose standard output is the secret.
        case command([String])
        /// A file only its owner may read.
        case file(String)
    }

    struct Settings: Equatable, Sendable {
        /// Claude's CLI.
        private(set) var cli: String?
        private(set) var codexCLI: String?
        private(set) var oauthToken: Secret?
        private(set) var retention = Ask.Retention()
    }

    static func settingsPath(home: String) -> String { home + "/.config/mcmonad/claude.json" }

    // The entire file has two levels of keys. Decode them as dictionaries
    // so an unrecognised key cannot silently switch off a privacy setting.
    private enum Value: Decodable {
        case text(String), command([String]), number(Decimal), invalid

        init(from decoder: Decoder) throws {
            let input = try decoder.singleValueContainer()
            if let text = try? input.decode(String.self) { self = .text(text) }
            else if let command = try? input.decode([String].self) { self = .command(command) }
            else if let number = try? input.decode(Decimal.self) { self = .number(number) }
            else { self = .invalid }
        }
    }

    static func parse(_ data: Data) -> Result<Settings, Problem> {
        Result { () throws(Problem) in
            typealias Section = [String: Value]
            guard let root = try? JSONDecoder().decode([String: Section].self, from: data) else {
                throw Problem("Expected a JSON object with an object for each settings section")
            }
            let keys: [String: Set<String>] = [
                "codex": ["cli"], "sdk": ["cli", "oauthTokenCommand", "oauthTokenFile"], "retention": ["receipts", "hours"]
            ]
            for (section, values) in root {
                guard let fields = keys[section] else { throw Problem("Expected only codex, sdk and retention sections") }
                for name in values.keys where !fields.contains(name) {
                    // Unknown names, like values, may themselves contain personal data.
                    if name == "apiKey" { throw Problem("unknown key \"\(section).apiKey\"") }
                    throw Problem("unknown key in \(section). Expected \(fields.sorted().joined(separator: ", "))")
                }
            }

            func path(_ value: Value?, _ name: String, allowHome: Bool = false) throws(Problem) -> String? {
                guard let value else { return nil }
                guard case .text(let path) = value, !path.utf8.contains(0),
                      path.hasPrefix("/") || (allowHome && path.hasPrefix("~/")) else {
                    throw Problem("\"\(name)\" must be an absolute path without a NUL byte")
                }
                return path
            }

            let token: Secret?
            let sdk = root["sdk", default: [:]]
            if let command = sdk["oauthTokenCommand"] {
                guard sdk["oauthTokenFile"] == nil else { throw Problem("\"sdk\" names both oauthTokenCommand and oauthTokenFile") }
                guard case .command(let argv) = command, let name = argv.first, !name.isEmpty,
                      argv.allSatisfy({ !$0.utf8.contains(0) }) else {
                    throw Problem("\"sdk.oauthTokenCommand\" needs a program and string arguments without NUL bytes")
                }
                token = .command(argv)
            } else {
                token = try path(sdk["oauthTokenFile"], "sdk.oauthTokenFile", allowHome: true).map(Secret.file)
            }

            var retention = Ask.Retention()
            if let raw = root["retention"]?["receipts"] {
                guard case .text(let text) = raw, let receipts = Ask.Retention.Receipts(rawValue: text) else {
                    throw Problem("\"retention.receipts\" is neither \"memory\" nor \"log\"")
                }
                retention.receipts = receipts
            }
            if let raw = root["retention"]?["hours"] {
                guard case .number(let n) = raw, let hours = Int(exactly: NSDecimalNumber(decimal: n)),
                      Ask.Retention.hourRange.contains(hours), n == Decimal(hours) else {
                    throw Problem("\"retention.hours\" is not a whole number from 1 to 168")
                }
                retention.hours = hours
            }
            return try Settings(cli: path(sdk["cli"], "sdk.cli"), codexCLI: path(root["codex"]?["cli"], "codex.cli"),
                                oauthToken: token, retention: retention)
        }
    }

    /// A token or key as printed or stored: one line, its trailing newline
    /// dropped, no whitespace inside, 32 to 512 characters.
    static func credential(_ raw: String) -> Result<String, Problem> {
        var s = raw
        while s.hasSuffix("\n") || s.hasSuffix("\r") { s.removeLast() }
        guard !s.utf8.contains(0) else { return .failure(Problem("contains a NUL byte")) }
        guard !s.contains(where: \.isWhitespace) else { return .failure(Problem("contains whitespace")) }
        guard (32...512).contains(s.count) else { return .failure(Problem("is \(s.count) characters, not 32 to 512")) }
        return .success(s)
    }

    /// A file mode that lets nobody but the owner read.
    static func ownerOnly(_ mode: Int) -> Bool { mode & 0o077 == 0 }

    // MARK: - The SDK route

    /// What the `init` line must say before an answer is believed: no tool
    /// but structured output, no MCP server, nothing asked.
    static func lockedDown(_ fields: Ask.Fields) -> String? {
        if fields.contains(.tools) {
            guard let tools = try? fields.decode([String].self, forKey: .tools) else { return "unreadable tool list" }
            if let extra = tools.first(where: { $0 != "StructuredOutput" }) { return "the session has the tool \(extra)" }
        }
        if fields.contains(.mcp_servers) {
            guard let servers = try? fields.nestedUnkeyedContainer(forKey: .mcp_servers) else { return "unreadable server list" }
            if !servers.isAtEnd { return "the session has \(servers.count ?? 1) MCP server(s)" }
        }
        guard fields[.permissionMode] == "dontAsk" else {
            return "the session's permission mode is \(fields[.permissionMode] ?? "unstated")"
        }
        return nil
    }
}
