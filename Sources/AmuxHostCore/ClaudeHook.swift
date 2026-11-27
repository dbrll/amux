import Foundation
import AmuxProtocol

/// `amux claude-hook`, a Claude Code SessionStart hook: records which Claude session runs in
/// which amux session, bound to the Claude process, so the host can resume it after a restart.
public enum ClaudeHook {
    /// Returns the written record, or nil outside an amux session or for an unusable event.
    @discardableResult
    public static func record(event: Data, environment: [String: String], agents: URL,
                              claudePID: Int32?, now: Date = Date()) throws -> URL? {
        guard let session = environment["AMUX_SESSION"], Naming.isSessionName(session),
              let fields = try JSONSerialization.jsonObject(with: event) as? [String: Any],
              let id = fields["session_id"] as? String, !id.isEmpty,
              let cwd = fields["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        let record = AgentRecord(agent: "claude", session_id: id, session_file: nil, cwd: cwd,
                                 agent_pid: claudePID, recorded_at: now.timeIntervalSince1970, origin: nil)
        let paths = HostPaths(support: agents.deletingLastPathComponent())
        let destination = agents.appendingPathComponent("\(session).json")
        try paths.writePrivate(JSONEncoder().encode(record), to: destination)
        return destination
    }

    /// Never prevents Claude Code from starting: failures are reported, exit status is 0.
    public static func run() -> Never {
        do {
            try record(event: FileHandle.standardInput.readDataToEndOfFile(), environment: ProcessInfo.processInfo.environment,
                       agents: HostRPC.support.appendingPathComponent("agents", isDirectory: true),
                       claudePID: ProcessLookup.ancestor(named: "claude"))
        } catch {
            fputs("amux SessionStart metadata not saved: \(error.localizedDescription)\n", stderr)
        }
        exit(0)
    }
}
