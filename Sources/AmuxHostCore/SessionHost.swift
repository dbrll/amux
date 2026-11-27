import Foundation
import CryptoKit
import os
import AmuxProtocol

private let logger = Logger(subsystem: "co.dbrll.amux", category: "host")

/// All host state and request handling. The socket loop is `HostServer` (`amux host`);
/// everything here can be driven from tests with a fake backend and clock.
public final class SessionHost {
    public struct Configuration {
        public var support: URL
        public var home: URL
        public var zmx: ZmxBackend
        public var session: SessionEnvironment
        public var processes: () -> [ProcessSnapshot]
        public var arguments: (Int32) -> [String]?
        /// Whether a registered viewer PID is still a live, foreground `amux` viewer.
        public var isViewerProcess: (Int32, Double?) -> Bool
        public var processStartTime: (Int32) -> Double?
        public var processDirectory: (Int32) -> String?
        /// Where Codex keeps its conversations.
        public var codexHome: URL
        public var now: () -> Date
        /// A session missing for this long while the host runs has ended and is forgotten.
        public var vanishGrace: TimeInterval
        public var replayTimeout: TimeInterval

        public init(support: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser, zmx: ZmxBackend,
                    session: SessionEnvironment,
                    processes: @escaping () -> [ProcessSnapshot] = ProcessTable.capture,
                    arguments: @escaping (Int32) -> [String]? = Restoration.arguments(pid:),
                    isViewerProcess: @escaping (Int32, Double?) -> Bool = { ForegroundTerminal.isActive(pid: $0, executable: "amux", observedAt: $1) },
                    processStartTime: @escaping (Int32) -> Double? = ProcessLookup.startTime(of:),
                    processDirectory: @escaping (Int32) -> String? = ProcessLookup.directory(of:),
                    codexHome: URL? = nil,
                    now: @escaping () -> Date = Date.init, vanishGrace: TimeInterval = 15, replayTimeout: TimeInterval = 10) {
            self.support = support; self.home = home; self.zmx = zmx; self.session = session; self.processes = processes
            self.arguments = arguments; self.isViewerProcess = isViewerProcess; self.processStartTime = processStartTime; self.now = now
            self.processDirectory = processDirectory
            self.codexHome = codexHome ?? ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
                ?? home.appendingPathComponent(".codex")
            self.vanishGrace = vanishGrace; self.replayTimeout = replayTimeout
        }
    }

    private let config: Configuration
    let paths: HostPaths
    private(set) var viewers: [String: StoredViewer]
    private(set) var sessions: [String: StoredSession]
    private var vanishedAt: [String: Date] = [:]
    /// `zmx attach` recreates a missing session: a viewer attaching while a session is being
    /// killed brings it back as a bare shell. Such sessions are killed again.
    private var killedAt: [String: Date] = [:]
    private var historyDigests: [String: SHA256.Digest] = [:]
    private var unreadableClaudeRecords: Set<Int32> = []

    public init(_ configuration: Configuration) throws {
        config = configuration
        paths = HostPaths(support: configuration.support)
        for directory in [paths.support, paths.agents, paths.history] { try paths.makePrivateDirectory(directory) }
        viewers = paths.load([String: StoredViewer].self, from: paths.viewers) ?? [:]
        sessions = paths.load([String: StoredSession].self, from: paths.sessions) ?? [:]
    }

    private var zmx: ZmxBackend { config.zmx }
    private func saveSessions() throws { try paths.persist(sessions, to: paths.sessions) }
    private func saveViewers() throws { try paths.persist(viewers, to: paths.viewers) }

    // MARK: Requests

    public func handle(_ request: RPCRequest) throws -> String {
        switch request.action {
        case .identity:
            return Installation.identity
        case .list:
            return ZmxList.filter(try zmx.listText()) { $0.hasPrefix(Naming.sessionPrefix) }
        case .create:
            guard let name = request.name, Naming.isSessionName(name),
                  let cwd = request.cwd, cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd) else {
                throw HostError("create requires an amux-* name and existing absolute cwd")
            }
            sessions[name] = StoredSession(name: name, cwd: cwd, createdAt: config.now().timeIntervalSince1970)
            try saveSessions()
            do { return try zmx.run(name, command: [config.session.shell, "-l"], cwd: cwd) }
            catch { sessions.removeValue(forKey: name); try? saveSessions(); throw error }
        case .kill:
            guard let name = request.name, Naming.isSessionName(name) else { throw HostError("only owned amux-* sessions may be killed") }
            let output = try zmx.kill(name)
            forget(name)
            killedAt[name] = config.now()
            try saveSessions()
            return output
        case .viewerRegister, .viewerPoll:
            return try registerOrPoll(request)
        case .viewerUnregister:
            guard let name = request.viewer, let pid = request.pid, viewers[name]?.pid == pid else { return "" }
            if name == Naming.mainViewer {
                viewers[name]?.lastSeen = nil; viewers[name]?.pid = nil; viewers[name]?.terminal = nil
            } else {
                viewers.removeValue(forKey: name)
            }
            try saveViewers()
            return ""
        case .viewerSelect:
            guard let name = request.viewer, Naming.isViewerName(name),
                  let session = request.session, Naming.isSessionName(session), let project = request.project else {
                throw HostError("viewer-select requires viewer, managed session, and project")
            }
            guard try zmx.list().contains(where: { $0.name == session }) else { throw HostError("session is not active: \(session)") }
            var viewer = viewers[name] ?? StoredViewer(name: name, generation: 0)
            viewer.session = session; viewer.project = project; viewer.generation += 1
            viewers[name] = viewer
            try saveViewers()
            logger.info("viewer selection name=\(name, privacy: .public) session=\(session, privacy: .public) generation=\(viewer.generation)")
            return try json(state(of: viewer))
        case .viewerClose:
            guard let name = request.viewer, viewers[name]?.pid != nil else { return "" }
            viewers[name]?.closing = true
            try saveViewers()
            logger.info("viewer closed by its sidebar name=\(name, privacy: .public)")
            return ""
        case .sidebarLoad:
            return (try? String(contentsOf: paths.sidebar, encoding: .utf8)) ?? "{}"
        case .sidebarSave:
            guard let state = request.state, (try? JSONDecoder().decode(SidebarState.self, from: Data(state.utf8))) != nil else {
                throw HostError("sidebar-save requires a sidebar state")
            }
            try paths.writePrivate(Data(state.utf8), to: paths.sidebar)
            return ""
        case .viewerList:
            let rows = viewers.values.filter(isActive).sorted { $0.name < $1.name }.map {
                ViewerConnection(name: $0.name, session: $0.session, project: $0.project, active: true, pid: $0.pid, terminal: $0.terminal)
            }
            return try json(rows)
        }
    }

    private func registerOrPoll(_ request: RPCRequest) throws -> String {
        let registering = request.action == .viewerRegister
        guard let name = request.viewer, Naming.isViewerName(name) else { throw HostError("invalid viewer name") }
        guard let pid = request.pid, pid > 1 else { throw HostError("viewer PID required") }
        var viewer = viewers[name] ?? StoredViewer(name: name, generation: 0)
        if !registering, viewer.pid == pid, viewer.closing == true {
            viewer.closing = nil; viewer.pid = nil; viewer.lastSeen = nil; viewer.terminal = nil
            if name == Naming.mainViewer { viewers[name] = viewer } else { viewers.removeValue(forKey: name) }
            try saveViewers()
            throw HostError("The amux sidebar was closed.", code: .viewerClosed)
        }
        if registering { viewer.closing = nil }
        // The last registration wins: the previous viewer learns it on its next poll and leaves.
        if let owner = viewer.pid, owner != pid {
            if !registering { throw HostError("amux moved to another terminal tab.", code: .viewerReplaced) }
            logger.info("viewer taken over name=\(name, privacy: .public) previous=\(owner) pid=\(pid)")
        }
        viewer.pid = pid
        if let terminal = request.terminal, !terminal.isValid { throw HostError("invalid terminal association") }
        if registering || request.terminal != nil { viewer.terminal = request.terminal }
        if registering, let session = viewer.session, !(try zmx.list().contains { $0.name == session }) {
            viewer.session = nil; viewer.project = nil; viewer.generation += 1
            logger.warning("stale viewer selection cleared name=\(name, privacy: .public) session=\(session, privacy: .public)")
        }
        viewer.lastSeen = config.now().timeIntervalSince1970
        viewers[name] = viewer
        if registering {
            try saveViewers()
            logger.info("viewer registered name=\(name, privacy: .public) terminal=\(viewer.terminal?.bundleIdentifier ?? "unknown", privacy: .public)")
        }
        return try json(state(of: viewer))
    }

    private func isActive(_ viewer: StoredViewer) -> Bool {
        guard let pid = viewer.pid, let seen = viewer.lastSeen, config.isViewerProcess(pid, seen) else { return false }
        return config.now().timeIntervalSince1970 - seen < 5
    }

    private func state(of viewer: StoredViewer) -> ViewerState {
        ViewerState(name: viewer.name, session: viewer.session, project: viewer.project, generation: viewer.generation, pid: viewer.pid, terminal: viewer.terminal)
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Drop everything known about a session that no longer exists. Viewers showing it go idle.
    private func forget(_ name: String) {
        sessions.removeValue(forKey: name)
        vanishedAt.removeValue(forKey: name)
        historyDigests.removeValue(forKey: name)
        for url in [paths.agent(name), paths.savedHistory(name), paths.replay(name), paths.ready(name)] {
            try? FileManager.default.removeItem(at: url)
        }
        var changed = false
        for key in Array(viewers.keys) where viewers[key]?.session == name {
            viewers[key]?.session = nil; viewers[key]?.project = nil; viewers[key]?.generation += 1; changed = true
        }
        if changed { try? saveViewers() }
    }

    // MARK: Session tracking

    /// Record each live session's directory and, with `captureForeground`, what to resume after a
    /// restart. With `pruneVanished`, sessions gone for `vanishGrace` (the shell exited) are forgotten.
    /// Never prune at startup or shutdown: then, missing sessions are the ones to restore.
    public func syncActiveSessions(captureForeground: Bool, pruneVanished: Bool = false) {
        let active: [ZmxSession]
        do { active = try zmx.list().filter { $0.name.hasPrefix(Naming.sessionPrefix) } }
        catch { logger.error("zmx list failed: \(error.localizedDescription, privacy: .public)"); return }
        let processes = captureForeground ? config.processes() : []
        var changed = false
        killedAt = killedAt.filter { config.now().timeIntervalSince($0.value) < 60 }
        for live in active {
            if killedAt[live.name] != nil {
                logger.warning("killed session came back; killing it again name=\(live.name, privacy: .public)")
                _ = try? zmx.kill(live.name)
                continue
            }
            vanishedAt.removeValue(forKey: live.name)
            var entry = sessions[live.name] ?? StoredSession(name: live.name, cwd: live.cwd, createdAt: config.now().timeIntervalSince1970)
            if !live.cwd.isEmpty { entry.cwd = live.cwd }
            if let pid = live.pid, entry.rootPID != pid || entry.rootStartedAt == nil {
                entry.rootPID = pid; entry.rootStartedAt = config.processStartTime(pid)
            }
            if captureForeground { updateRestoration(&entry, live: live, processes: processes) }
            if sessions[live.name] != entry { sessions[live.name] = entry; changed = true }
        }
        if pruneVanished { changed = pruneSessions(missingFrom: Set(active.map(\.name))) || changed }
        if changed {
            do { try saveSessions() } catch { logger.error("sessions save failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private func pruneSessions(missingFrom active: Set<String>) -> Bool {
        let now = config.now()
        var changed = false
        for name in Array(sessions.keys) where !active.contains(name) {
            if let entry = sessions[name], isStillRunning(entry) { vanishedAt.removeValue(forKey: name); continue }
            guard let since = vanishedAt[name] else { vanishedAt[name] = now; continue }
            if now.timeIntervalSince(since) >= config.vanishGrace {
                forget(name); changed = true
                logger.info("session ended; forgotten name=\(name, privacy: .public)")
            }
        }
        return changed
    }

    /// Its recorded root process is alive: the session exists whatever zmx lists.
    private func isStillRunning(_ entry: StoredSession) -> Bool {
        guard let pid = entry.rootPID, let started = entry.rootStartedAt else { return false }
        return config.processStartTime(pid) == started
    }

    private func updateRestoration(_ entry: inout StoredSession, live: ZmxSession, processes: [ProcessSnapshot]) {
        guard let pid = live.pid, let root = processes.first(where: { $0.pid == pid }), root.tty != "??",
              let foreground = processes.first(where: { $0.tty == root.tty && $0.isForeground && !$0.isShell }) else {
            // Idle shell. Keep a command typed back after a restart until the user runs or clears it.
            if !entry.awaitingManualCommand { entry.clearRestoration() }
            return
        }
        let start = config.now().timeIntervalSince1970 - foreground.elapsed
        let agent = Agent(foreground)
        func matches(_ record: AgentRecord) -> Bool {
            record.agent == agent?.rawValue && [record.agent_pid, record.parent_pid].contains { pid in
                pid != nil && Restoration.agentMatches(recordPID: pid, recordedAt: record.recorded_at, pid: foreground.pid, processStart: start)
            }
        }
        var record = loadAgent(live.name).flatMap { matches($0) ? $0 : nil }
        if record == nil, agent == .claude { record = claudeRegistryRecord(pid: foreground.pid).flatMap { matches($0) ? $0 : nil } }
        if record == nil, agent == .codex { record = codexRecord(foreground, start: start, processes: processes) }
        // Always replace the previous decision; a stale record must not suppress normal commands.
        entry.clearRestoration()
        if let record, let agent, agent.resume(agent == .pi ? record.session_file ?? "" : record.session_id ?? "") != nil {
            entry.agentToResume = true; entry.agentRecord = record
        } else if agent == .pi, case let candidates = piCandidates(cwd: entry.cwd, processStart: Date(timeIntervalSince1970: start)),
                  !candidates.isEmpty {
            // Candidates are suggestions only, even when exactly one file matches by date.
            entry.piCandidates = candidates
        } else if let arguments = config.arguments(foreground.pid) {
            // If argv cannot be read faithfully, do not fabricate a command from ps. An agent without a
            // known conversation is started again (never guess its ID); a one-shot task is only typed.
            entry.pendingCommand = Restoration.shellCommand(arguments: arguments)
            entry.pendingCommandRuns = agent.map { !$0.isOneShot(arguments) } ?? false
        }
    }

    private func codexRecord(_ process: ProcessSnapshot, start: Double, processes: [ProcessSnapshot]) -> AgentRecord? {
        guard let cwd = config.processDirectory(process.pid) else { return nil }
        let now = config.now().timeIntervalSince1970
        let folder = CodexSessions.canonical(cwd)
        // Other interactive Codex only: the shared daemon Codex starts runs in the same folder, without a terminal.
        let others = processes.filter { other in
            Agent(other) == .codex && other.pid != process.pid && other.tty != "??"
                && !(config.arguments(other.pid).map(Agent.codex.isOneShot) ?? false)
        }
        let laterStarts = others.compactMap { other -> Double? in
            config.processDirectory(other.pid).map(CodexSessions.canonical) == folder ? now - other.elapsed : nil
        }
        let conversations = CodexSessions(home: config.codexHome).conversations(since: start - 2, now: config.now())
        let id: String
        if let current = CodexSessions.current(in: conversations, cwd: cwd, start: start, laterStarts: laterStarts) {
            guard current.hasTurns else { return nil } // Nothing said yet: start Codex again instead.
            id = current.id
        } else if let arguments = config.arguments(process.pid), let index = arguments.firstIndex(of: "resume"),
                  index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
            id = arguments[index + 1] // `codex resume ID`, nothing new since.
        } else { return nil }
        return AgentRecord(agent: Agent.codex.rawValue, session_id: id, session_file: nil, cwd: cwd,
                           agent_pid: process.pid, recorded_at: now, origin: .codexSessions)
    }

    private func loadAgent(_ name: String) -> AgentRecord? {
        guard let record = paths.load(AgentRecord.self, from: paths.agent(name)), [Agent.claude, .pi, .opencode].map(\.rawValue).contains(record.agent) else { return nil }
        return record
    }

    private func claudeRegistryRecord(pid: Int32) -> AgentRecord? {
        let url = config.home.appendingPathComponent(".claude/sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let native = try? JSONDecoder().decode(ClaudeLiveRecord.self, from: data), native.pid == pid else {
            if unreadableClaudeRecords.insert(pid).inserted {
                logger.notice("unrecognized Claude session registry format pid=\(pid); run amux integrations install for exact resume")
            }
            return nil
        }
        return AgentRecord(agent: "claude", session_id: native.sessionId, session_file: nil, cwd: native.cwd,
                           agent_pid: native.pid, recorded_at: native.startedAt / 1000, origin: .claudeRegistry)
    }

    private func piCandidates(cwd: String, processStart: Date) -> [String] {
        let encoded = "--" + cwd.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-").replacingOccurrences(of: ":", with: "-") + "--"
        let directory = config.home.appendingPathComponent(".pi/agent/sessions/\(encoded)", isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return [] }
        return files.compactMap { url -> (String, Date)? in
            guard url.pathExtension == "jsonl", let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let modified = values.contentModificationDate,
                  modified >= processStart.addingTimeInterval(-2) else { return nil }
            return (url.path, modified)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    // MARK: History

    public func liveSessionNames() -> [String] {
        ((try? zmx.list()) ?? []).map(\.name).filter { $0.hasPrefix(Naming.sessionPrefix) }
    }

    /// Save a session's transcript, writing only when it changed since the last checkpoint.
    public func checkpointHistory(_ name: String) {
        do {
            let history = try zmx.history(name)
            let digest = SHA256.hash(data: history)
            let previous = historyDigests[name] ?? (try? Data(contentsOf: paths.savedHistory(name))).map { SHA256.hash(data: $0) }
            historyDigests[name] = digest
            guard previous != digest else { return }
            try paths.writePrivate(history, to: paths.savedHistory(name))
            logger.debug("history checkpoint session=\(name, privacy: .public) bytes=\(history.count)")
        } catch {
            logger.error("history checkpoint failed session=\(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    public func shutdown() {
        syncActiveSessions(captureForeground: true)
        for name in liveSessionNames() { checkpointHistory(name) }
        try? saveSessions()
        try? saveViewers()
    }

    // MARK: Restoration

    /// Recreate every known session missing from zmx (after a reboot or logout), replaying its
    /// transcript, then queue the agent or command it was running. Replays run concurrently.
    public func restoreMissingSessions() {
        syncActiveSessions(captureForeground: false)
        let active: Set<String>
        do { active = Set(try zmx.list().map(\.name)) }
        catch { logger.error("restore skipped; zmx list failed: \(error.localizedDescription, privacy: .public)"); return }
        var started: [StoredSession] = []
        for (name, entry) in sessions.sorted(by: { $0.key < $1.key }) where !active.contains(name) {
            if isStillRunning(entry) {
                logger.error("session not listed by zmx but still running; not recreated name=\(name, privacy: .public) (zmx version mismatch?)")
                continue
            }
            guard Naming.isSessionName(name), entry.cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: entry.cwd) else {
                logger.error("session restore skipped; invalid/missing project name=\(name, privacy: .public) cwd=\(entry.cwd, privacy: .public)")
                continue
            }
            do {
                try zmx.run(name, command: try restoredShell(name, entry: entry), cwd: entry.cwd)
                started.append(entry)
            } catch { logger.error("session restore failed name=\(name, privacy: .public): \(error.localizedDescription, privacy: .public)") }
        }
        guard !started.isEmpty else { return }
        // Do not type into a session while its transcript is still being printed.
        var replaying = Set(started.map(\.name))
        let deadline = Date().addingTimeInterval(config.replayTimeout)
        while !replaying.isEmpty, Date() < deadline {
            replaying = replaying.filter { !FileManager.default.fileExists(atPath: paths.ready($0).path) }
            if !replaying.isEmpty { Thread.sleep(forTimeInterval: 0.05) }
        }
        Thread.sleep(forTimeInterval: 0.25) // Let the shell draw its prompt.
        var changed = false
        for var entry in started {
            let name = entry.name
            try? FileManager.default.removeItem(at: paths.ready(name))
            guard !replaying.contains(name) else {
                logger.error("history replay did not finish; no command sent name=\(name, privacy: .public)")
                continue
            }
            do {
                if let resume = resumeCommand(for: entry) {
                    try zmx.send(name, text: resume.text + (resume.autoRun ? "\r" : ""))
                    logger.info("agent resume queued session=\(name, privacy: .public) autoRun=\(resume.autoRun)")
                } else if let command = entry.pendingCommand, !command.isEmpty, entry.pendingCommandRuns {
                    try zmx.send(name, text: command + "\r")
                    logger.info("agent relaunched without a conversation session=\(name, privacy: .public)")
                } else if let command = entry.pendingCommand, !command.isEmpty {
                    try zmx.send(name, text: command) // No Return: the user reviews and runs it.
                    entry.awaitingManualCommand = true; sessions[name] = entry; changed = true
                }
                logger.info("session restored name=\(name, privacy: .public) cwd=\(entry.cwd, privacy: .public)")
            } catch { logger.error("session command restore failed name=\(name, privacy: .public): \(error.localizedDescription, privacy: .public)") }
        }
        if changed { try? saveSessions() }
    }

    private func restoredShell(_ name: String, entry: StoredSession) throws -> [String] {
        let history = (try? Data(contentsOf: paths.savedHistory(name))) ?? Data()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss z"
        var restored = Restoration.transcript(String(decoding: history, as: UTF8.self)) +
            "\r\n── restored after restart (\(formatter.string(from: config.now()))) ──\r\n"
        if !entry.piCandidates.isEmpty {
            let choices = entry.piCandidates.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "\n")
            restored += Restoration.transcript("amux: Pi session not confirmed. Resume manually.\n\(choices)\nUse: pi --session '<file>'\n")
        }
        // Stream a private file BEFORE the interactive shell starts: no ARG_MAX limit,
        // no cursor restoration over the new prompt, no concurrent line-editor redraw.
        try paths.writePrivate(Data(restored.utf8), to: paths.replay(name))
        try? FileManager.default.removeItem(at: paths.ready(name))
        guard let bootstrap = Restoration.replayBootstrap(path: paths.replay(name).path, readyPath: paths.ready(name).path,
                                                          shell: [config.session.shell, "-l"]) else {
            throw HostError("invalid history replay path")
        }
        return ["/bin/sh", "-c", bootstrap]
    }

    /// Agents recorded by an integration resume automatically. A session found only through
    /// Claude's undocumented registry is typed back without Return, for the user to confirm.
    func resumeCommand(for entry: StoredSession) -> (text: String, autoRun: Bool)? {
        guard entry.agentToResume, let record = entry.agentRecord, record.agent_pid != nil, record.recorded_at != nil,
              let agent = Agent(rawValue: record.agent),
              let arguments = agent.resume(agent == .pi ? record.session_file ?? "" : record.session_id ?? "") else { return nil }
        let cwd = record.cwd.hasPrefix("/") ? record.cwd : entry.cwd
        guard let changeDirectory = Restoration.shellCommand(arguments: ["cd", cwd]),
              let resume = Restoration.shellCommand(arguments: arguments) else { return nil }
        // Every source is bound to the agent's PID and start time: resume without asking.
        return ("\(changeDirectory) && \(resume)", true)
    }
}

extension StoredViewer {
    init(name: String, generation: Int) { self.init(name: name, session: nil, project: nil, generation: generation, lastSeen: nil, pid: nil, terminal: nil) }
}
