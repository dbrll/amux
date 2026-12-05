import Foundation
import Darwin
import os
import AmuxProtocol
import AmuxTerminal

private let logger = Logger(subsystem: "co.dbrll.amux", category: "view")
nonisolated(unsafe) private var stopping: Int32 = 0
nonisolated(unsafe) private var continued: Int32 = 0
// Plain functions, not closures: a closure written in @MainActor code checks its isolation
// when called, which deadlocks inside a signal handler.
private func requestStop(_: Int32) { stopping = 1 }
private func noteContinued(_: Int32) { continued = 1 }
@MainActor private var zmx = ""
@MainActor private var client: pid_t?
@MainActor private var sidebars: [pid_t] = []

/// Start (or bring forward) the sidebar; it detaches itself, but stays our child until reaped.
@MainActor private func openSidebar() {
    do { sidebars.append(try SidebarLauncher.launch()) }
    catch { logger.error("\(error.localizedDescription, privacy: .public)") }
}
@MainActor private func reapSidebars() {
    sidebars.removeAll { pid in
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        return result == pid || (result < 0 && errno == ECHILD)
    }
}

/// Modes a full-screen program of the previous session may have left on in the terminal. Keyboard
/// ones matter most: left on, the next shell receives `ESC[27;2;67~` instead of a capital C.
private func resetTerminal() {
    let bytes = "\u{1B}[?1049l\u{1B}[?1047l\u{1B}[?47l" +
        "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1004l\u{1B}[?1005l\u{1B}[?1006l\u{1B}[?1015l" +
        "\u{1B}[?2004l\u{1B}[?2026l\u{1B}[?25h\u{1B}[?1l\u{1B}[?6l\u{1B}[?7h" +
        // xterm modifyOtherKeys off; kitty keyboard flags: pop every pushed level, then clear.
        "\u{1B}[>4;0m\u{1B}[<99u\u{1B}[=0u" +
        "\u{1B}[!p\u{1B}[H\u{1B}[2J\u{1B}[3J"
    try? FileHandle.standardOutput.write(contentsOf: Data(bytes.utf8))
}

@MainActor private func replayHistory(_ session: String) throws {
    let start = DispatchTime.now().uptimeNanoseconds
    let data = try Subprocess.capture(zmx, ["history", session, "--vt"])
    try FileHandle.standardOutput.write(contentsOf: data)
    let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    logger.info("history replay session=\(session, privacy: .public) bytes=\(data.count) elapsed_ms=\(ms)")
}

@MainActor private func spawnAttach(_ session: String) throws -> pid_t {
    let values = [zmx, "attach", session].map { strdup($0) }
    var argv = values + [nil]
    let path = strdup(zmx)
    var child: pid_t = 0
    let result = argv.withUnsafeMutableBufferPointer { posix_spawn(&child, path, nil, nil, $0.baseAddress!, environ) }
    values.forEach { free($0) }; free(path)
    guard result == 0 else { throw NSError(domain: "AMUXView", code: Int(result), userInfo: [NSLocalizedDescriptionKey: "zmx attach spawn failed: \(String(cString: strerror(result)))"]) }
    return child
}

private func stopAttach(_ pid: pid_t) {
    var status: Int32 = 0
    let existing = waitpid(pid, &status, WNOHANG)
    if existing == pid || (existing < 0 && errno == ECHILD) { return }
    if !ForegroundTerminal.ownsInput() {
        // Only our attach child, never the zmx daemon. A background client must
        // not run terminal-restoration code over the foreground shell/new viewer.
        _ = kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return
    }
    _ = kill(pid, SIGHUP)
    _ = kill(pid, SIGCONT) // Let a suspended attach client handle HUP and exit.
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid || (result < 0 && errno == ECHILD) { return }
        if result < 0 && errno != EINTR { break }
        usleep(10_000)
    }
    logger.warning("attach did not stop on HUP; sending TERM to client pid=\(pid)")
    _ = kill(pid, SIGTERM)
    for _ in 0..<100 {
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid || (result < 0 && errno == ECHILD) { return }
        usleep(10_000)
    }
    _ = kill(pid, SIGKILL); _ = waitpid(pid, &status, 0)
}

/// Clear the screen, replay the session's history, then attach. Nil when the session cannot be shown.
/// `stillSelected` is asked last: attaching to a session being closed would recreate it.
@MainActor private func attach(_ session: String, project: String, stillSelected: () -> Bool) throws -> pid_t? {
    resetTerminal()
    do { try replayHistory(session) }
    catch {
        logger.error("history replay failed; not attaching to a missing session: \(error.localizedDescription, privacy: .public)")
        return nil
    }
    guard stopping == 0, stillSelected() else { return nil }
    let title = "\(URL(fileURLWithPath: project).lastPathComponent) / \(session)"
    try FileHandle.standardOutput.write(contentsOf: Data("\u{1B}]2;\(title)\u{7}".utf8))
    let pid = try spawnAttach(session)
    logger.info("attach started session=\(session, privacy: .public) pid=\(pid)")
    return pid
}

/// The cwd zmx reports for a session: its project in the sidebar.
private func project(of session: String) throws -> String? {
    ZmxList.parse(try HostRPC.call(RPCRequest(action: .list)).output).first { $0.name == session }?.cwd
}

/// The terminal side of a tab: shows the session selected for viewer `viewerName`, follows
/// switches from the sidebar, and leaves every session running when it stops. With `session`,
/// a secondary tab: it shows that session only, and stops with it.
@MainActor
enum Viewer {
    static func run(name viewerName: String, openPanel: Bool, session initialSession: String? = nil) -> Never {
        do { zmx = try Installation.requireZmx() }
        catch { fputs("amux: \(error.localizedDescription)\n", stderr); exit(1) }
        let viewerPID = getpid()
        var hostTerminal = TerminalIntegration.detect()
        guard ForegroundTerminal.ownsInput() else {
            fputs("amux: run it in the foreground. Use fg to resume a suspended job.\n", stderr)
            exit(1)
        }
        // Isolated runs (tests) must not script the user's terminal.
        if hostTerminal?.bundleIdentifier == TerminalScripting.ghostty, !Installation.isIsolated {
            hostTerminal?.surface = TerminalScripting.findOwnSurface { try? FileHandle.standardOutput.write(contentsOf: Data($0.utf8)) }
        }
        var savedTerminal = termios()
        let haveTerminal = tcgetattr(STDIN_FILENO, &savedTerminal) == 0
        for sig in [SIGHUP, SIGTERM, SIGINT, SIGTTIN, SIGTTOU] { _ = signal(sig, requestStop) }
        _ = signal(SIGPIPE, SIG_IGN)
        _ = signal(SIGCONT, noteContinued)
        var exitCode: Int32 = 0
        var replaced = false, closed = false
        do {
            let registered = try HostConnection.callWhenReady(RPCRequest(action: .viewerRegister, viewer: viewerName, pid: viewerPID, terminal: hostTerminal), cancelled: { stopping != 0 || !ForegroundTerminal.ownsInput() })
            defer {
                if let client { stopAttach(client) }
                if ForegroundTerminal.ownsInput() {
                    if haveTerminal { _ = tcsetattr(STDIN_FILENO, TCSANOW, &savedTerminal) }
                    resetTerminal()
                }
                _ = try? HostRPC.call(RPCRequest(action: .viewerUnregister, viewer: viewerName, pid: viewerPID))
                logger.info("viewer stopped; backend session left running name=\(viewerName, privacy: .public)")
            }
            if openPanel { openSidebar() }
            var current = try JSONDecoder().decode(ViewerState.self, from: Data(registered.output.utf8))
            if let initialSession {
                guard let project = try project(of: initialSession) else { throw HostError("session is not active: \(initialSession)") }
                let reply = try HostRPC.call(RPCRequest(action: .viewerSelect, viewer: viewerName, session: initialSession, project: project))
                current = try JSONDecoder().decode(ViewerState.self, from: Data(reply.output.utf8))
            }
            var generation: Int? = nil
            var retryAt = Date.distantPast
            logger.info("viewer ready name=\(viewerName, privacy: .public) session=\(current.session ?? "none", privacy: .public)")
            var lastPollError = ""
            let unchanged = { (state: ViewerState) in {
                guard let reply = try? HostRPC.call(RPCRequest(action: .viewerPoll, viewer: viewerName, pid: viewerPID)),
                      let now = try? JSONDecoder().decode(ViewerState.self, from: Data(reply.output.utf8)) else { return false }
                return now.generation == state.generation && now.session == state.session
            } }
            var nextHostWake = Date.distantPast
            while stopping == 0 {
                guard ForegroundTerminal.ownsInput() else { break }
                reapSidebars()
                if continued != 0 {
                    continued = 0
                    if openPanel { openSidebar() }
                }
                do {
                    let reply = try HostRPC.call(RPCRequest(action: .viewerPoll, viewer: viewerName, pid: viewerPID, terminal: hostTerminal))
                    current = try JSONDecoder().decode(ViewerState.self, from: Data(reply.output.utf8))
                    lastPollError = ""
                } catch {
                    if stopping != 0 || !ForegroundTerminal.ownsInput() { break }
                    if (error as? HostError)?.code == .viewerReplaced { replaced = true; break }
                    if (error as? HostError)?.code == .viewerClosed { closed = true; break }
                    let message = error.localizedDescription
                    if HostConnection.isTransient(error), Date() >= nextHostWake {
                        HostConnection.wakeInstalledHost(); nextHostWake = Date().addingTimeInterval(1)
                    }
                    if message != lastPollError { logger.error("host poll failed: \(message, privacy: .public)"); lastPollError = message }
                    usleep(200_000); continue
                }

                if generation != current.generation {
                    logger.info("switch begin viewer=\(viewerName, privacy: .public) generation=\(current.generation) session=\(current.session ?? "none", privacy: .public)")
                    if let client { stopAttach(client); logger.info("old attach stopped pid=\(client)"); resetTerminal() }
                    client = nil
                    generation = current.generation
                    guard let session = current.session, let project = current.project else {
                        if initialSession != nil { break } // Its session was closed.
                        usleep(200_000); continue
                    }
                    client = try attach(session, project: project, stillSelected: unchanged(current))
                    if client == nil { retryAt = Date().addingTimeInterval(1) }
                    continue
                }

                if let pid = client {
                    var status: Int32 = 0
                    let result = waitpid(pid, &status, WNOHANG)
                    if result == pid {
                        client = nil; resetTerminal(); retryAt = Date().addingTimeInterval(0.5)
                        logger.info("attach ended session=\(current.session ?? "none", privacy: .public) status=\(status)")
                        if initialSession != nil { break }
                    } else if result < 0 && errno != EINTR { client = nil; retryAt = Date().addingTimeInterval(0.5) }
                } else if let session = current.session, let project = current.project, Date() >= retryAt {
                    client = try attach(session, project: project, stillSelected: unchanged(current))
                    if client == nil { retryAt = Date().addingTimeInterval(1) }
                }
                usleep(200_000)
            }
        } catch {
            if stopping == 0 && ForegroundTerminal.ownsInput() { fputs("amux: \(error.localizedDescription)\n", stderr); exitCode = 1 }
        }
        if replaced { fputs("amux: moved to another terminal tab. Run amux here to bring it back.\n", stderr) }
        if closed { fputs("amux: the amux sidebar was closed. Sessions keep running. Run amux to get them back.\n", stderr) }
        exit(exitCode)
    }
}
