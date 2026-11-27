import Foundation
import Testing
import AmuxProtocol
@testable import AmuxHostCore

struct ClaudeHookTests {
    private func agents() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amux-hook-\(UUID().uuidString)/agents", isDirectory: true)
    }
    private let event = Data(#"{"session_id":"exact-id","cwd":"/project with spaces","hook_event_name":"SessionStart"}"#.utf8)

    @Test func recordsTheExactSessionPrivatelyAndAtomically() throws {
        let directory = agents()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let now = Date()
        let url = try #require(try ClaudeHook.record(event: event, environment: ["AMUX_SESSION": "amux-test"], agents: directory, claudePID: 123, now: now))
        #expect(url == directory.appendingPathComponent("amux-test.json"))
        let record = try JSONDecoder().decode(AgentRecord.self, from: Data(contentsOf: url))
        #expect(record == AgentRecord(agent: "claude", session_id: "exact-id", session_file: nil, cwd: "/project with spaces",
                                      agent_pid: 123, recorded_at: now.timeIntervalSince1970, origin: nil))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["amux-test.json"])
    }

    @Test func ignoresForeignSessionsAndUnusableEvents() throws {
        let directory = agents()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        #expect(try ClaudeHook.record(event: event, environment: ["AMUX_SESSION": "foreign-do-not-touch"], agents: directory, claudePID: 1) == nil)
        #expect(try ClaudeHook.record(event: event, environment: [:], agents: directory, claudePID: 1) == nil)
        #expect(try ClaudeHook.record(event: Data(#"{"session_id":"x","cwd":"relative"}"#.utf8), environment: ["AMUX_SESSION": "amux-test"],
                                      agents: directory, claudePID: 1) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func claudeIsFoundAmongTheAncestorsOnly() {
        let table: [Int32: (ppid: Int32, name: String)] = [100: (99, "sh"), 99: (50, "claude"), 50: (1, "zsh"), 7: (1, "zsh")]
        #expect(ProcessLookup.ancestor(named: "claude", of: 100, lookup: { table[$0] }) == 99)
        #expect(ProcessLookup.ancestor(named: "claude", of: 7, lookup: { table[$0] }) == nil)
        #expect(ProcessLookup.ancestor(named: "claude", of: 99, lookup: { table[$0] }) == nil, "the process itself is not its ancestor")
        #expect(ProcessLookup.parent(of: getpid())?.ppid == getppid())
    }
}

struct ProcessLookupTests {
    @Test func zombiesHaveNoStartTime() throws {
        #expect(ProcessLookup.startTime(of: getpid()) != nil)
        var pid: pid_t = 0
        let argv = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, environ) == 0)
        func state() -> String {
            (try? Subprocess.capture("/bin/ps", ["-o", "stat=", "-p", String(pid)])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        var tries = 0
        while !state().contains("Z"), tries < 200 { usleep(10_000); tries += 1 } // Exited, not reaped.
        #expect(state().contains("Z"))
        #expect(ProcessLookup.startTime(of: pid) == nil)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}
