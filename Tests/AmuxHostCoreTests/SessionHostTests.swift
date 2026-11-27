import Foundation
import Testing
import AmuxProtocol
@testable import AmuxHostCore

/// In-memory zmx. With `executeRuns`, the session command really runs (restore bootstraps).
private final class FakeZmx: ZmxBackend {
    var live: [String: (pid: Int32, cwd: String)] = [:]
    var histories: [String: Data] = [:]
    var runs: [(name: String, command: [String])] = []
    var sent: [(name: String, text: String)] = []
    var executeRuns = false
    private var nextPID: Int32 = 1000

    func listText() throws -> String {
        live.sorted { $0.key < $1.key }.map {
            "  name=\($0.key)\tpid=\($0.value.pid)\tclients=0\tcwd=\(URL(fileURLWithPath: $0.value.cwd).absoluteString)"
        }.joined(separator: "\n")
    }
    func run(_ name: String, command: [String], cwd: String) throws -> String {
        nextPID += 1
        live[name] = (nextPID, cwd)
        runs.append((name, command))
        if executeRuns {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command[0]); process.arguments = Array(command.dropFirst())
            process.standardOutput = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
        }
        return "session \"\(name)\" created\n"
    }
    func send(_ name: String, text: String) throws { sent.append((name, text)) }
    func kill(_ name: String) throws -> String { live.removeValue(forKey: name); return "killed \(name)\n" }
    func history(_ name: String) throws -> Data {
        guard let data = histories[name] else { throw HostError("no session \(name)") }
        return data
    }
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("amux-host-test-\(UUID().uuidString)")
    var support: URL { root.appendingPathComponent("support") }
    var home: URL { root.appendingPathComponent("home") }
    var project: URL { root.appendingPathComponent("project") }
    let zmx = FakeZmx()
    var now = Date()
    var processes: [ProcessSnapshot] = []
    var arguments: [Int32: [String]] = [:]
    var liveViewers: Set<Int32> = []
    /// Root processes alive although zmx does not list them (another zmx version).
    var unlisted: Set<Int32> = []
    var directories: [Int32: String] = [:]
    var codexHome: URL { root.appendingPathComponent("codex") }

    init() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    /// A new host over the same files, as after a host restart.
    func host() throws -> SessionHost {
        try SessionHost(.init(support: support, home: home, zmx: zmx, session: SessionEnvironment(shell: "/usr/bin/true", lang: "fr_FR.UTF-8"),
                              processes: { self.processes }, arguments: { self.arguments[$0] },
                              isViewerProcess: { pid, _ in self.liveViewers.contains(pid) },
                              processStartTime: { pid in
                                  self.unlisted.contains(pid) || self.zmx.live.values.contains { $0.pid == pid } ? Double(pid) : nil
                              },
                              processDirectory: { self.directories[$0] ?? self.project.path }, codexHome: codexHome,
                              now: { self.now }, vanishGrace: 15, replayTimeout: 5))
    }

    @discardableResult
    func create(_ host: SessionHost, name: String = "amux-one") throws -> String {
        _ = try host.handle(RPCRequest(action: .create, name: name, cwd: project.path))
        return name
    }

    /// The session's shell is running `command` as its foreground job.
    func foreground(_ session: String, pid: Int32, command: String, elapsed: TimeInterval = 100) {
        let root = zmx.live[session]!.pid
        processes = [
            ProcessSnapshot(pid: root, pgid: root, tpgid: pid, tty: "ttys009", elapsed: 200, state: "Ss", command: "-zsh"),
            ProcessSnapshot(pid: pid, pgid: pid, tpgid: pid, tty: "ttys009", elapsed: elapsed, state: "S+", command: command),
        ]
    }

    /// A Codex conversation file, as its daemon writes it.
    func codexConversation(_ id: String, at date: Date, cwd: String, said: Bool) throws {
        let day = DateFormatter(); day.dateFormat = "yyyy/MM/dd"
        let stamp = DateFormatter(); stamp.locale = Locale(identifier: "en_US_POSIX"); stamp.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let header = #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)","originator":"codex-tui"}}"#
        try write(header + "\n" + (said ? #"{"type":"response_item","payload":{}}"# + "\n" : ""),
                  to: codexHome.appendingPathComponent("sessions/\(day.string(from: date))/rollout-\(stamp.string(from: date))-\(id).jsonl"))
    }

    func write(_ json: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
}

struct SessionLifecycleTests {
    @Test func createStartsTheUserLoginShell() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        try fixture.create(host)
        #expect(fixture.zmx.runs.map(\.command) == [["/usr/bin/true", "-l"]])
        #expect(host.sessions["amux-one"]?.cwd == fixture.project.path)
    }

    @Test func createRejectsForeignNamesAndMissingDirectories() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        #expect(throws: HostError.self) { try host.handle(RPCRequest(action: .create, name: "other", cwd: fixture.project.path)) }
        #expect(throws: HostError.self) { try host.handle(RPCRequest(action: .create, name: "amux-x", cwd: "/does/not/exist")) }
        #expect(fixture.zmx.runs.isEmpty)
    }

    @Test func killForgetsTheSessionAndIdlesItsViewers() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.zmx.histories[name] = Data("hello".utf8)
        host.checkpointHistory(name)
        _ = try host.handle(RPCRequest(action: .viewerSelect, viewer: "tab", session: name, project: fixture.project.path))
        let generation = try #require(host.viewers["tab"]?.generation)
        _ = try host.handle(RPCRequest(action: .kill, name: name))
        #expect(host.sessions[name] == nil)
        #expect(!FileManager.default.fileExists(atPath: host.paths.savedHistory(name).path))
        #expect(host.viewers["tab"]?.session == nil)
        #expect(host.viewers["tab"]?.generation == generation + 1)
    }

    @Test func anExitedSessionIsForgottenAfterTheGracePeriod() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        host.syncActiveSessions(captureForeground: true, pruneVanished: true)
        fixture.zmx.live.removeValue(forKey: name) // The user typed `exit`.
        host.syncActiveSessions(captureForeground: true, pruneVanished: true)
        fixture.now += 10
        host.syncActiveSessions(captureForeground: true, pruneVanished: true)
        #expect(host.sessions[name] != nil)
        fixture.now += 6
        host.syncActiveSessions(captureForeground: true, pruneVanished: true)
        #expect(host.sessions[name] == nil)
        #expect(try fixture.host().sessions[name] == nil) // Not resurrected by a restart.
    }

    @Test func aSessionThatComesBackIsNotForgotten() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        let saved = try #require(fixture.zmx.live[name])
        fixture.zmx.live.removeValue(forKey: name)
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        fixture.zmx.live[name] = saved
        fixture.now += 10
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        fixture.zmx.live.removeValue(forKey: name)
        fixture.now += 10
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        #expect(host.sessions[name] != nil)
    }

    @Test func aRunningSessionZmxCannotListIsNeitherForgottenNorRecreated() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        fixture.unlisted.insert(try #require(fixture.zmx.live[name]).pid)
        fixture.zmx.live.removeValue(forKey: name) // e.g. a zmx 1.x client and a 0.8 daemon.
        for _ in 0..<3 {
            fixture.now += 20
            host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        }
        #expect(host.sessions[name] != nil)
        let runs = fixture.zmx.runs.count
        try fixture.host().restoreMissingSessions()
        #expect(fixture.zmx.runs.count == runs, "no second session under the same name")
    }

    @Test func startupAndShutdownNeverPrune() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.zmx.live.removeValue(forKey: name) // Logout: zmx went down first.
        fixture.now += 60
        host.syncActiveSessions(captureForeground: true)
        host.shutdown()
        #expect(try fixture.host().sessions[name] != nil)
    }

    @Test func historyIsWrittenOnlyWhenItChanges() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        let file = host.paths.savedHistory(name)
        fixture.zmx.histories[name] = Data("one".utf8)
        host.checkpointHistory(name)
        #expect(try Data(contentsOf: file) == Data("one".utf8))
        try Data("marker".utf8).write(to: file)
        host.checkpointHistory(name)
        #expect(try Data(contentsOf: file) == Data("marker".utf8))
        fixture.zmx.histories[name] = Data("two".utf8)
        host.checkpointHistory(name)
        #expect(try Data(contentsOf: file) == Data("two".utf8))
    }
}

struct RestorationAfterRestartTests {
    /// Record what the session runs, lose every zmx session, start a new host.
    private func restart(_ fixture: Fixture, _ host: SessionHost) throws -> SessionHost {
        host.syncActiveSessions(captureForeground: true)
        host.shutdown()
        fixture.zmx.live.removeAll()
        fixture.zmx.executeRuns = true
        let restarted = try fixture.host()
        restarted.restoreMissingSessions()
        return restarted
    }

    @Test func replaysTheTranscriptThroughShAndTheLoginShell() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.zmx.histories[name] = Data("previous output\n".utf8)
        host.checkpointHistory(name)
        _ = try restart(fixture, host)
        let command = try #require(fixture.zmx.runs.last?.command)
        #expect(command.prefix(2) == ["/bin/sh", "-c"])
        #expect(command[2].hasSuffix("exec '/usr/bin/true' '-l'"))
        #expect(fixture.zmx.live[name] != nil)
        #expect(fixture.zmx.sent.isEmpty)
    }

    @Test func aCommandIsTypedBackWithoutReturn() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 600, command: "make test")
        fixture.arguments[600] = ["make", "test; rm -rf /"]
        let restarted = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'make' 'test; rm -rf /'"])
        #expect(restarted.sessions[name]?.awaitingManualCommand == true)
    }

    @Test func claudeRecordedByTheHookResumesAutomatically() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "claude")
        let recorded = fixture.now.timeIntervalSince1970 - 50
        try fixture.write(#"{"agent":"claude","session_id":"abc-123","cwd":"\#(fixture.project.path)","agent_pid":500,"recorded_at":\#(recorded)}"#,
                          to: host.paths.agent(name))
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'cd' '\(fixture.project.path)' && 'claude' '--resume' 'abc-123'\r"])
    }

    @Test func claudeFoundOnlyInItsRegistryResumesAutomatically() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "/opt/bin/claude --continue")
        let started = (fixture.now.timeIntervalSince1970 - 50) * 1000
        try fixture.write(#"{"pid":500,"sessionId":"abc-123","cwd":"\#(fixture.project.path)","startedAt":\#(started),"extra":true}"#,
                          to: fixture.home.appendingPathComponent(".claude/sessions/500.json"))
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'cd' '\(fixture.project.path)' && 'claude' '--resume' 'abc-123'\r"])
    }

    @Test(arguments: [(["claude"], "'claude'\r"), (["claude", "-p", "summarize"], "'claude' '-p' 'summarize'")])
    func claudeWithoutAConversationIsStartedAgainButAPromptIsNotRerun(arguments: [String], typed: String) throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: arguments.joined(separator: " "))
        fixture.arguments[500] = arguments // No registry file: no conversation to resume.
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == [typed])
    }

    @Test func codexIsResumedFromItsConversationFile() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "codex", elapsed: 100)
        fixture.arguments[500] = ["codex"]
        let started = fixture.now.addingTimeInterval(-100)
        try fixture.codexConversation("old-before-start", at: started.addingTimeInterval(-600), cwd: fixture.project.path, said: true)
        try fixture.codexConversation("elsewhere", at: started.addingTimeInterval(5), cwd: "/somewhere/else", said: true)
        try fixture.codexConversation("01a21cd1-e9c5-7403", at: started.addingTimeInterval(1), cwd: fixture.project.path, said: true)
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'cd' '\(fixture.project.path)' && 'codex' 'resume' '01a21cd1-e9c5-7403'\r"])
    }

    @Test func theDaemonCodexStartsInTheSameFolderDoesNotOwnTheConversation() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "codex", elapsed: 100)
        fixture.arguments[500] = ["codex"]
        fixture.processes.append(ProcessSnapshot(pid: 600, pgid: 600, tpgid: -1, tty: "??", elapsed: 98, state: "S",
                                                 command: "/Users/me/.codex/packages/bin/codex app-server --managed-daemon"))
        fixture.arguments[600] = ["/Users/me/.codex/packages/bin/codex", "app-server", "--managed-daemon"]
        try fixture.codexConversation("said-later", at: fixture.now.addingTimeInterval(-30), cwd: fixture.project.path, said: true)
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'cd' '\(fixture.project.path)' && 'codex' 'resume' 'said-later'\r"])
    }

    @Test func anEmptyCodexConversationStartsCodexAgain() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "codex", elapsed: 100)
        fixture.arguments[500] = ["codex"]
        try fixture.codexConversation("nothing-said", at: fixture.now.addingTimeInterval(-99), cwd: fixture.project.path, said: false)
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'codex'\r"])
    }

    @Test func aLaterCodexInTheSameFolderOwnsTheNewerConversation() {
        let conversations = [
            CodexSessions.Conversation(id: "second", cwd: "/p", created: 1_000, hasTurns: true),
            CodexSessions.Conversation(id: "first", cwd: "/p", created: 500, hasTurns: true),
        ]
        #expect(CodexSessions.current(in: conversations, cwd: "/p", start: 400, laterStarts: [900])?.id == "first")
        #expect(CodexSessions.current(in: conversations, cwd: "/p", start: 900, laterStarts: [400])?.id == "second")
        #expect(CodexSessions.current(in: conversations, cwd: "/q", start: 400, laterStarts: [])?.id == nil)
    }

    @Test func openCodeIsResumedFromItsPluginRecordEvenFromAChildProcess() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "opencode")
        let recorded = fixture.now.timeIntervalSince1970 - 50
        try fixture.write(#"{"agent":"opencode","session_id":"ses_de32c9e84ffe","cwd":"\#(fixture.project.path)","agent_pid":501,"parent_pid":500,"recorded_at":\#(recorded)}"#,
                          to: host.paths.agent(name))
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == ["'cd' '\(fixture.project.path)' && 'opencode' '--session' 'ses_de32c9e84ffe'\r"])
    }

    @Test(arguments: [
        (["codex", "exec", "fix the build"], "'codex' 'exec' 'fix the build'"),
        (["opencode", "run", "fix the build"], "'opencode' 'run' 'fix the build'"),
        (["pi", "-p", "fix the build"], "'pi' '-p' 'fix the build'"),
        (["opencode"], "'opencode'\r"),
        (["codex", "--model", "o3"], "'codex' '--model' 'o3'\r"),
    ])
    func agentsWithoutAConversationStartAgainButOneShotTasksAreOnlyTyped(arguments: [String], typed: String) throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: arguments.joined(separator: " "))
        fixture.arguments[500] = arguments
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.map(\.text) == [typed])
    }

    @Test func anUnrecognizedRegistryIsIgnored() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "claude")
        try fixture.write(#"{"pid":"500","session":"abc"}"#, to: fixture.home.appendingPathComponent(".claude/sessions/500.json"))
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.isEmpty)
    }

    @Test func anAgentRecordFromAnotherProcessIsNotResumed() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        fixture.foreground(name, pid: 500, command: "claude")
        let recorded = fixture.now.timeIntervalSince1970 - 50
        try fixture.write(#"{"agent":"claude","session_id":"abc","cwd":"/","agent_pid":499,"recorded_at":\#(recorded)}"#, to: host.paths.agent(name))
        _ = try restart(fixture, host)
        #expect(fixture.zmx.sent.isEmpty)
    }
}

struct ViewerTests {
    @Test func aNewTabTakesTheMainViewerOverWithItsSession() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let session = try fixture.create(host)
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "main", pid: 100))
        _ = try host.handle(RPCRequest(action: .viewerSelect, viewer: "main", session: session, project: "/"))
        fixture.liveViewers = [100, 200]
        let reply = try host.handle(RPCRequest(action: .viewerRegister, viewer: "main", pid: 200))
        let state = try JSONDecoder().decode(ViewerState.self, from: Data(reply.utf8))
        #expect(state.pid == 200 && state.session == session, "the new tab shows what the old one showed")
        #expect(throws: HostError("amux moved to another terminal tab.", code: .viewerReplaced)) {
            try host.handle(RPCRequest(action: .viewerPoll, viewer: "main", pid: 100))
        }
        _ = try host.handle(RPCRequest(action: .viewerUnregister, viewer: "main", pid: 100)) // Too late: ignored.
        #expect(host.viewers["main"]?.pid == 200)
    }

    @Test func aKilledSessionRecreatedByALateAttachIsKilledAgain() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let name = try fixture.create(host)
        _ = try host.handle(RPCRequest(action: .kill, name: name))
        fixture.zmx.live[name] = (4242, "/") // zmx attach brought it back.
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        #expect(fixture.zmx.live[name] == nil)
        #expect(host.sessions[name] == nil, "it must not be adopted")
        fixture.now += 61
        fixture.zmx.live[name] = (4243, "/") // Much later: a session of that name is legitimate.
        host.syncActiveSessions(captureForeground: false, pruneVanished: true)
        #expect(host.sessions[name] != nil)
    }

    @Test func quittingTheSidebarStopsItsTabsButNotTheNextOne() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        let session = try fixture.create(host)
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "main", pid: 100))
        _ = try host.handle(RPCRequest(action: .viewerSelect, viewer: "main", session: session, project: "/"))
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "view-300", pid: 300))
        _ = try host.handle(RPCRequest(action: .viewerClose, viewer: "main"))
        _ = try host.handle(RPCRequest(action: .viewerClose, viewer: "view-300"))
        for (name, pid) in [("main", Int32(100)), ("view-300", 300)] {
            #expect(throws: HostError("The amux sidebar was closed.", code: .viewerClosed)) {
                try host.handle(RPCRequest(action: .viewerPoll, viewer: name, pid: pid))
            }
        }
        #expect(host.viewers["view-300"] == nil)
        let next = try JSONDecoder().decode(ViewerState.self, from: Data(try host.handle(RPCRequest(action: .viewerRegister, viewer: "main", pid: 200)).utf8))
        #expect(next.session == session, "amux again shows what was on screen")
        _ = try host.handle(RPCRequest(action: .viewerPoll, viewer: "main", pid: 200))
    }

    @Test func theSidebarStateBelongsToTheEnvironment() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        #expect(try host.handle(RPCRequest(action: .sidebarLoad)) == "{}")
        let state = #"{"projectPaths":["/p"],"sessionTitles":{"amux-one":"Training"},"projectTitles":{"/p":"GPT"}}"#
        _ = try host.handle(RPCRequest(action: .sidebarSave, state: state))
        let loaded = try JSONDecoder().decode(SidebarState.self, from: Data(try host.handle(RPCRequest(action: .sidebarLoad)).utf8))
        #expect(loaded.sessionTitles == ["amux-one": "Training"] && loaded.projectTitle("/p") == "GPT")
        #expect(throws: HostError("sidebar-save requires a sidebar state")) {
            try host.handle(RPCRequest(action: .sidebarSave, state: "not json"))
        }
        let mode = try FileManager.default.attributesOfItem(atPath: host.paths.sidebar.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func secondaryViewersAreForgottenWhenTheyStop() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "view-300", pid: 300))
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "main", pid: 100))
        _ = try host.handle(RPCRequest(action: .viewerUnregister, viewer: "view-300", pid: 300))
        _ = try host.handle(RPCRequest(action: .viewerUnregister, viewer: "main", pid: 100))
        #expect(host.viewers["view-300"] == nil)
        #expect(host.viewers["main"] != nil, "the main viewer keeps its session for the next tab")
    }

    @Test func listShowsOnlyLiveRecentViewers() throws {
        let fixture = try Fixture()
        let host = try fixture.host()
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "b", pid: 200))
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "a", pid: 100))
        _ = try host.handle(RPCRequest(action: .viewerRegister, viewer: "dead", pid: 300))
        fixture.liveViewers = [100, 200]
        func listed() throws -> [String] {
            try JSONDecoder().decode([ViewerConnection].self, from: Data(host.handle(RPCRequest(action: .viewerList)).utf8)).map(\.name)
        }
        #expect(try listed() == ["a", "b"])
        fixture.now += 6
        #expect(try listed() == [])
    }
}

struct EnvironmentTests {
    @Test func sessionsGetTheUserLocale() {
        #expect(SessionEnvironment.lang(environment: ["LANG": "de_DE.UTF-8"], localeIdentifier: "fr_FR") == "de_DE.UTF-8")
        #expect(SessionEnvironment.lang(environment: [:], localeIdentifier: "fr_FR@rg=bezzzz", isInstalled: { _ in true }) == "fr_FR.UTF-8")
        #expect(SessionEnvironment.lang(environment: [:], localeIdentifier: "fr-CA", isInstalled: { $0 == "fr_CA.UTF-8" }) == "fr_CA.UTF-8")
        #expect(SessionEnvironment.lang(environment: [:], localeIdentifier: "en_FR", isInstalled: { _ in false }) == "en_US.UTF-8")
        #expect(SessionEnvironment.lang(environment: [:], localeIdentifier: "fr_FR") == "fr_FR.UTF-8") // Installed on macOS.
    }

    @Test func sessionsGetTheUserShell() {
        #expect(SessionEnvironment.validShell("/opt/homebrew/bin/fish", isExecutable: { _ in true }) == "/opt/homebrew/bin/fish")
        #expect(SessionEnvironment.validShell("/missing/shell", isExecutable: { _ in false }) == "/bin/zsh")
        #expect(SessionEnvironment.validShell("relative", isExecutable: { _ in true }) == "/bin/zsh")
        #expect(SessionEnvironment.validShell(nil, isExecutable: { _ in true }) == "/bin/zsh")
        #expect(SessionEnvironment.loginShell().hasPrefix("/"))
    }
}

struct ProcessTableTests {
    @Test func parsesPaddedColumnsAndKeepsCommandSpacing() {
        let text = """
              1     1     0 ??          10-02:03:04 Ss   /sbin/launchd
          70451 70451 70460 ttys009       01:02:03 Ss   -zsh
          70460 70460 70460 ttys009          02:05 S+   claude  --resume  "x y"
        bad line
        """
        let rows = ProcessTable.parse(text)
        #expect(rows.count == 3)
        let tenDays: TimeInterval = 10 * 86400 + 2 * 3600 + 3 * 60 + 4
        #expect(rows[0].elapsed == tenDays)
        #expect(rows[1].isShell && !rows[1].isForeground)
        #expect(rows[2] == ProcessSnapshot(pid: 70460, pgid: 70460, tpgid: 70460, tty: "ttys009", elapsed: 125, state: "S+", command: "claude  --resume  \"x y\""))
        #expect(Agent(rows[2]) == .claude && rows[2].isForeground)
    }

    @Test func rejectsMalformedElapsedTimes() {
        #expect(ProcessTable.elapsed("05") == nil)
        #expect(ProcessTable.elapsed("x-01:02") == nil)
        #expect(ProcessTable.elapsed("1:2:3:4") == nil)
        #expect(ProcessTable.elapsed("01:02") == 62)
    }

    @Test func capturesTheRealProcessTable() {
        #expect(ProcessTable.capture().contains { $0.pid == getpid() })
    }
}
