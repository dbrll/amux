import Foundation
import Darwin
import AmuxProtocol

struct StoredViewer: Codable, Equatable {
    var name: String
    var session: String?
    var project: String?
    var generation: Int
    var lastSeen: Double?
    var pid: Int32?
    var terminal: TerminalApplication?
    /// Its sidebar was quit; the viewer learns it at its next poll and stops.
    var closing: Bool? = nil
}

/// Written by an integration (`agents/NAME.json`: Claude hook, Pi extension, OpenCode plugin),
/// or synthesized by the host from Claude's per-PID registry or Codex's conversation files.
struct AgentRecord: Codable, Equatable {
    enum Origin: String, Codable { case integration, claudeRegistry = "claude-registry", codexSessions = "codex-sessions" }
    var agent: String
    var session_id: String?
    var session_file: String?
    var cwd: String
    var agent_pid: Int32?
    /// The OpenCode plugin may run in a child of the process in the foreground.
    var parent_pid: Int32? = nil
    var recorded_at: Double?
    /// Absent in files written by the integrations.
    var origin: Origin?
}

/// Claude Code's undocumented live registry (`~/.claude/sessions/PID.json`). Only the
/// fields below are read; any other shape is ignored.
struct ClaudeLiveRecord: Decodable {
    var pid: Int32
    var sessionId: String
    var cwd: String
    var startedAt: Double
}

struct StoredSession: Codable, Equatable {
    var name: String
    var cwd: String
    var createdAt: Double
    /// Last foreground command, shell-quoted, typed back without Return after a restart.
    var pendingCommand: String?
    /// Run `pendingCommand` instead of only typing it: an interactive Claude without a known conversation.
    var pendingCommandRuns = false
    var agentRecord: AgentRecord?
    var awaitingManualCommand = false
    var agentToResume = false
    var piCandidates: [String] = []
    /// The session's root process as last listed by zmx. While it runs, the session exists,
    /// even if a zmx client of another version cannot list it.
    var rootPID: Int32?
    var rootStartedAt: Double?

    init(name: String, cwd: String, createdAt: Double) { self.name = name; self.cwd = cwd; self.createdAt = createdAt }

    private enum CodingKeys: String, CodingKey {
        case name, cwd, createdAt, pendingCommand, pendingCommandRuns, agentRecord, awaitingManualCommand, agentToResume, piCandidates, rootPID, rootStartedAt
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        cwd = try values.decode(String.self, forKey: .cwd)
        createdAt = try values.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        pendingCommand = try values.decodeIfPresent(String.self, forKey: .pendingCommand)
        pendingCommandRuns = try values.decodeIfPresent(Bool.self, forKey: .pendingCommandRuns) ?? false
        agentRecord = try values.decodeIfPresent(AgentRecord.self, forKey: .agentRecord)
        awaitingManualCommand = try values.decodeIfPresent(Bool.self, forKey: .awaitingManualCommand) ?? false
        agentToResume = try values.decodeIfPresent(Bool.self, forKey: .agentToResume) ?? false
        piCandidates = try values.decodeIfPresent([String].self, forKey: .piCandidates) ?? []
        rootPID = try values.decodeIfPresent(Int32.self, forKey: .rootPID)
        rootStartedAt = try values.decodeIfPresent(Double.self, forKey: .rootStartedAt)
    }

    mutating func clearRestoration() {
        pendingCommand = nil; pendingCommandRuns = false; agentRecord = nil; awaitingManualCommand = false; agentToResume = false; piCandidates = []
    }
}

/// Every file the host owns under the support directory.
struct HostPaths {
    let support: URL
    var viewers: URL { support.appendingPathComponent("viewers.json") }
    var sessions: URL { support.appendingPathComponent("sessions.json") }
    var sidebar: URL { support.appendingPathComponent("sidebar.json") }
    var agents: URL { support.appendingPathComponent("agents", isDirectory: true) }
    var history: URL { support.appendingPathComponent("history", isDirectory: true) }
    func agent(_ name: String) -> URL { agents.appendingPathComponent("\(name).json") }
    func savedHistory(_ name: String) -> URL { history.appendingPathComponent("\(name).txt") }
    func replay(_ name: String) -> URL { history.appendingPathComponent("\(name).replay") }
    func ready(_ name: String) -> URL { history.appendingPathComponent("\(name).ready") }

    func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(url.path, 0o700)
    }
    /// Atomic replace; the file is never readable by others, not even briefly.
    func writePrivate(_ data: Data, to url: URL) throws {
        try makePrivateDirectory(url.deletingLastPathComponent())
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        let error = errno
        close(fd)
        guard written, rename(temporary, url.path) == 0 else {
            let failure = written ? errno : error
            unlink(temporary)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
    func persist<T: Encodable>(_ value: T, to url: URL) throws { try writePrivate(JSONEncoder().encode(value), to: url) }
    func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
