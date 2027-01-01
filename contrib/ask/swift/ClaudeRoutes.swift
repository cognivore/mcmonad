import Foundation
import MCProcess

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// The effects behind `ClaudeAccess`: reading the settings file, and
/// fetching the OAuth token from the command or file it names.
/// Secrets live only in these functions' locals and the child's
/// environment; nothing here logs or keeps one.
enum ClaudeRoutes {
    /// The settings, or why they are unusable. No file: the defaults (the
    /// CLI's own login, receipts logged for a day).
    static func loadSettings() -> Result<ClaudeAccess.Settings, ClaudeAccess.Problem> {
        let path = ClaudeAccess.settingsPath(home: NSHomeDirectory())
        guard let data = FileManager.default.contents(atPath: path) else {
            return FileManager.default.fileExists(atPath: path)
                ? .failure(ClaudeAccess.Problem("\(path) cannot be read")) : .success(ClaudeAccess.Settings())
        }
        return ClaudeAccess.parse(data).mapError { ClaudeAccess.Problem("\(path): \($0.why)") }
    }

    /// How long a credential command may take (it may ask for a touch).
    static let commandDeadline: TimeInterval = 60

    /// The secret, or why it could not be had (never the secret's text).
    static func fetch(_ secret: ClaudeAccess.Secret, deadline: TimeInterval = commandDeadline,
                      permits: @escaping @Sendable () -> Bool = { true }) async -> Result<String, ClaudeAccess.Problem> {
        switch secret {
        case .file(let raw):
            let path = raw.hasPrefix("~/") ? NSHomeDirectory() + String(raw.dropFirst(1)) : raw
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mode = attrs[.posixPermissions] as? Int,
                  let owner = attrs[.ownerAccountID] as? Int
            else { return .failure(ClaudeAccess.Problem("\(path) cannot be read")) }
            guard owner == Int(getuid()), ClaudeAccess.ownerOnly(mode) else {
                return .failure(ClaudeAccess.Problem("\(path) must be yours and readable by you alone (chmod 600)"))
            }
            guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else {
                return .failure(ClaudeAccess.Problem("\(path) cannot be read"))
            }
            return ClaudeAccess.credential(text).mapError { ClaudeAccess.Problem("\(path) \($0.why)") }
        case .command(let argv):
            guard let name = argv.first, !name.isEmpty else { return .failure(ClaudeAccess.Problem("No credential program was specified.")) }
            return await command(name, Array(argv.dropFirst()), deadline, permits).flatMap {
                ClaudeAccess.credential($0).mapError { ClaudeAccess.Problem("\(name) printed a value that \($0.why)") }
            }
        }
    }

    private static func command(_ name: String, _ arguments: [String], _ deadline: TimeInterval,
                                _ permits: @escaping @Sendable () -> Bool) async -> Result<String, ClaudeAccess.Problem> {
        let env = ProcessInfo.processInfo.environment
        let user = env["USER"] ?? NSUserName()
        let path = Ask.CLI(inherited: env, home: NSHomeDirectory(), user: user).helperPath
        let executable: String
        if name.hasPrefix("/") {
            executable = name
        } else if let found = path.split(separator: ":").map({ "\($0)/\(name)" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            executable = found
        } else {
            return .failure(ClaudeAccess.Problem("\(name) is not on \(path)"))
        }
        var childEnv = env
        childEnv["PATH"] = path
        do {
            let helper = Helper(executable, arguments, environment: childEnv, limit: 64 * 1024)
            let result = try await helper.run(timeout: deadline, permits: permits)
            guard result.status == .exited(0) else {
                return .failure(ClaudeAccess.Problem("\(name) \(result.status)"))
            }
            guard let text = String(data: result.stdout, encoding: .utf8) else {
                return .failure(ClaudeAccess.Problem("The credential command did not return UTF-8."))
            }
            return .success(text)
        } catch Helper.Failure.expired {
            return .failure(ClaudeAccess.Problem("\(name) did not finish before its deadline"))
        } catch {
            return .failure(ClaudeAccess.Problem("\(name): \(error.localizedDescription)"))
        }
    }
}
