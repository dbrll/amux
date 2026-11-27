import Foundation
import AmuxProtocol

/// What lets amux resume each coding agent exactly: Claude Code's SessionStart hook, the Pi
/// extension, the OpenCode plugin. Codex needs nothing: amux reads its conversation files.
/// Only for agents used on this Mac; never over a file of the user's; uninstall removes only
/// what amux installed and nobody changed.
public struct Integrations {
    public enum Agent: String, CaseIterable, Sendable {
        case claude, pi, codex, opencode

        public var title: String {
            switch self {
            case .claude: "Claude Code"
            case .pi: "Pi"
            case .codex: "Codex"
            case .opencode: "OpenCode"
            }
        }
    }

    public enum State: Equatable, Sendable {
        /// The agent is not used on this Mac.
        case unused
        case installed
        case notInstalled
        /// Nothing to install.
        case builtIn
        /// A file of the user's is in the way; left alone.
        case blocked(String)
    }

    public struct Change: Equatable, Sendable {
        public var agent: Agent
        public var state: State
        /// This run installed or removed something.
        public var changed: Bool
        public var detail: String?
    }

    public var home: URL
    public var environment: [String: String]
    /// How Claude Code runs the hook: `amux claude-hook`, or this binary's path when amux is not on the PATH.
    public var hookCommand: String

    public init(home: URL, environment: [String: String], hookCommand: String) {
        self.home = home; self.environment = environment; self.hookCommand = hookCommand
    }

    /// The user's: `amux claude-hook` when the PATH leads to this binary, else its path.
    public static func live() -> Integrations {
        let environment = ProcessInfo.processInfo.environment
        let executable = Installation.executable
        let onPath = (environment["PATH"] ?? "").split(separator: ":").contains { folder in
            URL(fileURLWithPath: "\(folder)/amux").resolvingSymlinksInPath() == executable
        }
        let path = executable.path
        let quoted = path.allSatisfy { $0.isLetter || $0.isNumber || "/._-".contains($0) } ? path
            : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return Integrations(home: FileManager.default.homeDirectoryForCurrentUser, environment: environment,
                            hookCommand: (onPath ? "amux" : quoted) + " claude-hook")
    }

    /// Once per Mac, at the first setup; afterwards only `amux integrations install` installs,
    /// so an integration the user removed stays removed. Nil when already done.
    public func installOnce(marker: URL) -> [Change]? {
        guard !exists(marker) else { return nil }
        let changes = install()
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker.path, contents: Data())
        return changes
    }

    // MARK: Locations

    var claudeDirectory: URL { directory("CLAUDE_CONFIG_DIR") ?? home.appendingPathComponent(".claude") }
    var claudeSettings: URL { claudeDirectory.appendingPathComponent("settings.json") }
    var claudeBackup: URL { claudeDirectory.appendingPathComponent("settings.json.amux-backup") }
    var piDirectory: URL { home.appendingPathComponent(".pi/agent") }
    var piExtension: URL { piDirectory.appendingPathComponent("extensions/amux-session.ts") }
    var codexDirectory: URL { directory("CODEX_HOME") ?? home.appendingPathComponent(".codex") }
    var openCodeDirectory: URL {
        (directory("XDG_CONFIG_HOME") ?? home.appendingPathComponent(".config")).appendingPathComponent("opencode")
    }
    var openCodeData: URL {
        (directory("XDG_DATA_HOME") ?? home.appendingPathComponent(".local/share")).appendingPathComponent("opencode")
    }
    var openCodePlugin: URL { openCodeDirectory.appendingPathComponent("plugin/amux-session.ts") }

    private func directory(_ variable: String) -> URL? {
        environment[variable].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func isUsed(_ agent: Agent) -> Bool {
        switch agent {
        case .claude: exists(claudeDirectory) || onPath("claude")
        case .pi: exists(piDirectory)
        case .codex: exists(codexDirectory) || onPath("codex")
        case .opencode: exists(openCodeDirectory) || exists(openCodeData) || onPath("opencode")
        }
    }

    private func onPath(_ name: String) -> Bool {
        (environment["PATH"] ?? "").split(separator: ":").contains { folder in
            folder.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: "\(folder)/\(name)")
        }
    }

    // MARK: Status, install, uninstall

    public func status() -> [Change] {
        Agent.allCases.map { Change(agent: $0, state: state($0), changed: false, detail: nil) }
    }

    func state(_ agent: Agent) -> State {
        guard isUsed(agent) else { return .unused }
        switch agent {
        case .codex: return .builtIn
        case .pi: return fileState(piExtension, source: PiExtension.source)
        case .opencode: return fileState(openCodePlugin, source: OpenCodePlugin.source)
        case .claude:
            guard exists(claudeSettings) else { return .notInstalled }
            guard let settings = readClaudeSettings() else { return .blocked("\(display(claudeSettings)) is not valid JSON") }
            return Self.hasHook(settings) ? .installed : .notInstalled
        }
    }

    private func fileState(_ url: URL, source: String) -> State {
        guard exists(url) else { return .notInstalled }
        return (try? String(contentsOf: url, encoding: .utf8)) == source ? .installed : .blocked("\(display(url)) is not amux's")
    }

    public func install() -> [Change] {
        Agent.allCases.map { agent in
            let before = state(agent)
            guard before == .notInstalled else { return Change(agent: agent, state: before, changed: false, detail: nil) }
            do {
                let detail: String
                switch agent {
                case .pi:
                    try write(PiExtension.source, to: piExtension)
                    detail = display(piExtension)
                case .opencode:
                    try write(OpenCodePlugin.source, to: openCodePlugin)
                    detail = display(openCodePlugin)
                case .claude:
                    detail = try installClaudeHook()
                case .codex:
                    return Change(agent: agent, state: before, changed: false, detail: nil)
                }
                return Change(agent: agent, state: .installed, changed: true, detail: detail)
            } catch {
                return Change(agent: agent, state: .blocked(error.localizedDescription), changed: false, detail: nil)
            }
        }
    }

    public func uninstall() -> [Change] {
        Agent.allCases.map { agent in
            let before = state(agent)
            guard before == .installed else { return Change(agent: agent, state: before, changed: false, detail: nil) }
            do {
                switch agent {
                case .pi: try FileManager.default.removeItem(at: piExtension)
                case .opencode: try FileManager.default.removeItem(at: openCodePlugin)
                case .claude: try uninstallClaudeHook()
                case .codex: break
                }
                return Change(agent: agent, state: .notInstalled, changed: true, detail: nil)
            } catch {
                return Change(agent: agent, state: .blocked(error.localizedDescription), changed: false, detail: nil)
            }
        }
    }

    private func write(_ source: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url, options: .atomic)
    }

    // MARK: Claude Code settings

    /// `amux claude-hook`, by name or by path, quoted or not.
    static func isHook(_ command: String) -> Bool {
        let command = command.trimmingCharacters(in: .whitespaces)
        guard command.hasSuffix(" claude-hook") else { return false }
        var program = command.dropLast(" claude-hook".count).trimmingCharacters(in: .whitespaces)
        if program.count >= 2, let quote = program.first, "'\"".contains(quote), program.last == quote {
            program = String(program.dropFirst().dropLast())
        } else if program.contains(where: \.isWhitespace) { return false }
        return (program as NSString).lastPathComponent == "amux"
    }

    private static func groups(_ settings: [String: Any]) -> [[String: Any]] {
        ((settings["hooks"] as? [String: Any])?["SessionStart"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    private static func commands(_ group: [String: Any]) -> [String] {
        (group["hooks"] as? [Any])?.compactMap { ($0 as? [String: Any])?["command"] as? String } ?? []
    }

    static func hasHook(_ settings: [String: Any]) -> Bool {
        groups(settings).contains { commands($0).contains(where: isHook) }
    }

    private func readClaudeSettings() -> [String: Any]? {
        guard let data = try? Data(contentsOf: claudeSettings) else { return nil }
        if data.allSatisfy({ [0x20, 0x0A, 0x0D, 0x09].contains($0) }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func installClaudeHook() throws -> String {
        var settings = exists(claudeSettings) ? readClaudeSettings() ?? [:] : [:]
        let entry: [String: Any] = ["SessionStart": [["hooks": [["type": "command", "command": hookCommand]]]]]
        if settings["hooks"] == nil, let text = try? String(contentsOf: claudeSettings, encoding: .utf8),
           let end = text.lastIndex(of: "}") {
            // Added as text, so the user's file keeps its order and layout.
            let json = try JSONSerialization.data(withJSONObject: entry, options: [.prettyPrinted, .withoutEscapingSlashes])
            let block = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\n", with: "\n  ")
            let before = text[..<end]
            let separator = before.trimmingCharacters(in: .whitespacesAndNewlines) == "{" ? "" : ","
            let edited = before.replacingOccurrences(of: "\\s*$", with: "", options: .regularExpression)
                + "\(separator)\n  \"hooks\": \(block)\n" + text[end...]
            try writeClaudeSettings(text: edited)
            return "SessionStart hook in \(display(claudeSettings)), previous file in \(claudeBackup.lastPathComponent)"
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        var sessionStart = hooks["SessionStart"] as? [Any] ?? []
        sessionStart.append(["hooks": [["type": "command", "command": hookCommand]]])
        hooks["SessionStart"] = sessionStart
        settings["hooks"] = hooks
        let backup = try writeClaudeSettings(settings)
        return "SessionStart hook in \(display(claudeSettings))" + (backup ? ", previous file in \(claudeBackup.lastPathComponent)" : "")
    }

    private func uninstallClaudeHook() throws {
        guard var settings = readClaudeSettings(), var hooks = settings["hooks"] as? [String: Any],
              let sessionStart = hooks["SessionStart"] as? [Any] else { return }
        let kept = sessionStart.compactMap { item -> Any? in
            guard var group = item as? [String: Any], let entries = group["hooks"] as? [Any] else { return item }
            let others = entries.filter { !Self.isHook(($0 as? [String: Any])?["command"] as? String ?? "") }
            if others.count == entries.count { return item }
            if others.isEmpty { return nil }
            group["hooks"] = others
            return group
        }
        if kept.isEmpty { hooks.removeValue(forKey: "SessionStart") } else { hooks["SessionStart"] = kept }
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        _ = try writeClaudeSettings(settings)
    }

    private func writeClaudeSettings(_ settings: [String: Any]) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return try writeClaudeSettings(text: String(decoding: data, as: UTF8.self) + "\n")
    }

    /// Keeps the previous file next to it and its permissions. Returns whether there was one.
    @discardableResult
    private func writeClaudeSettings(text: String) throws -> Bool {
        let previous = try? Data(contentsOf: claudeSettings)
        let permissions = (try? FileManager.default.attributesOfItem(atPath: claudeSettings.path))?[.posixPermissions]
        try FileManager.default.createDirectory(at: claudeDirectory, withIntermediateDirectories: true)
        if let previous { try previous.write(to: claudeBackup, options: .atomic) }
        try Data(text.utf8).write(to: claudeSettings, options: .atomic)
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: claudeSettings.path)
        }
        return previous != nil
    }

    // MARK: Report

    func display(_ url: URL) -> String {
        url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
    }

    /// One aligned line per agent.
    public static func report(_ changes: [Change], uninstalling: Bool = false) -> String {
        let width = Agent.allCases.map(\.title.count).max()!
        return changes.map { change in
            let text: String
            switch change.state {
            case .unused: text = "not used on this Mac"
            case .builtIn: text = uninstalling ? "nothing to remove" : "nothing to install, amux reads its conversation files"
            case .installed: text = change.changed ? "installed: \(change.detail ?? "")" : "installed"
            case .notInstalled: text = change.changed ? "removed" : "not installed"
            case .blocked(let reason): text = "left alone: \(reason)"
            }
            return "  " + change.agent.title.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + text
        }.joined(separator: "\n")
    }
}
