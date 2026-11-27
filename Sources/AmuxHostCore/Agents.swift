import Foundation
import AmuxProtocol

/// The coding agents amux resumes after a restart. Each one is recognized in the foreground of a
/// session, and resumed by its own command once its conversation is known exactly.
enum Agent: String, CaseIterable {
    case claude, pi, codex, opencode

    init?(_ process: ProcessSnapshot) {
        switch process.executable {
        case "claude": self = .claude
        case "codex": self = .codex
        case "opencode": self = .opencode
        case "pi": self = .pi
        default:
            guard process.command.contains("pi-coding-agent") else { return nil }
            self = .pi
        }
    }

    /// The command resuming a conversation: an ID, or for Pi its session file.
    func resume(_ conversation: String) -> [String]? {
        switch self {
        case .pi:
            guard conversation.hasPrefix("/"), FileManager.default.fileExists(atPath: conversation) else { return nil }
            return ["pi", "--session", conversation]
        case .claude, .codex, .opencode:
            guard conversation.range(of: "^[A-Za-z0-9._-]{1,128}$", options: .regularExpression) != nil else { return nil }
            switch self {
            case .claude: return ["claude", "--resume", conversation]
            case .codex: return ["codex", "resume", conversation]
            default: return ["opencode", "--session", conversation]
            }
        }
    }

    /// Started for one task rather than as an interactive session: running it again would redo the task.
    func isOneShot(_ arguments: [String]) -> Bool {
        let options = arguments.dropFirst()
        switch self {
        case .claude, .pi:
            return options.contains { $0 == "-p" || $0 == "--print" }
        case .codex:
            // Every subcommand but resume and fork works without the interactive interface.
            return options.first.map { Self.codexCommands.contains($0) } ?? false
        case .opencode:
            return options.first.map { Self.opencodeCommands.contains($0) } ?? false
        }
    }

    private static let codexCommands: Set<String> = [
        "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server", "remote-control", "app", "completion",
        "update", "doctor", "sandbox", "debug", "apply", "a", "queue", "archive", "delete", "migrate-rollouts",
        "unarchive", "cloud", "exec-server", "features", "help", "agents",
    ]
    private static let opencodeCommands: Set<String> = [
        "completion", "acp", "mcp", "attach", "run", "debug", "providers", "auth", "agent", "upgrade", "uninstall",
        "serve", "web", "models", "stats", "export", "import", "github", "pr", "session", "plugin", "db",
    ]
}

/// Codex keeps no per-process record: its shared daemon writes one file per conversation,
/// `sessions/YYYY/MM/DD/rollout-<local time>-<id>.jsonl`, whose first line gives its id and folder.
struct CodexSessions {
    struct Conversation: Equatable {
        var id: String
        var cwd: String
        var created: Double
        /// More than the header: something was said. An empty conversation is not worth resuming.
        var hasTurns: Bool
    }

    var home: URL

    /// Conversations started at or after `since`, newest first.
    func conversations(since: Double, now: Date = Date()) -> [Conversation] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let first = max(Date(timeIntervalSince1970: since), now.addingTimeInterval(-7 * 86400))
        var day = calendar.startOfDay(for: first), found: [Conversation] = []
        while day <= now {
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let folder = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                guard let created = Self.created(name), created >= since,
                      let conversation = Self.read(folder.appendingPathComponent(name), created: created) else { continue }
                found.append(conversation)
            }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        return found.sorted { $0.created > $1.created }
    }

    /// `rollout-2026-11-27T12-44-08-<id>.jsonl`, in local time.
    static func created(_ name: String) -> Double? {
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.count > 27 else { return nil }
        let stamp = String(name.dropFirst(8).prefix(19))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return formatter.date(from: stamp)?.timeIntervalSince1970
    }

    static func read(_ url: URL, created: Double) -> Conversation? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 1 << 20)) ?? Data()
        guard let newline = data.firstIndex(of: 0x0A),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["type"] as? String == "session_meta", let payload = header["payload"] as? [String: Any],
              let id = payload["id"] as? String, let cwd = payload["cwd"] as? String else { return nil }
        let rest = data[data.index(after: newline)...]
        return Conversation(id: id, cwd: cwd, created: created, hasTurns: rest.contains { $0 != 0x0A && $0 != 0x20 })
    }

    /// The conversation of a Codex process: the newest one started in its folder since it started,
    /// and before another Codex started in the same folder.
    static func current(in conversations: [Conversation], cwd: String, start: Double, laterStarts: [Double]) -> Conversation? {
        let folder = canonical(cwd)
        let next = laterStarts.filter { $0 > start }.min() ?? .infinity
        return conversations.first { canonical($0.cwd) == folder && $0.created >= start - 2 && $0.created < next - 1 }
    }

    static func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
}
