import Foundation
import Darwin
import AmuxProtocol
import AmuxHostCore
import AmuxSidebar
import AmuxSetup

let usage = """
usage: amux                          show sessions in this terminal tab, and display the sidebar
       amux view                     show sessions in this terminal tab
       amux view --session SESSION   show only this session in this terminal tab
       amux panel                    display the sidebar alone
       amux remote DEST              show the sessions of DEST over SSH, with their own sidebar
       amux list | create DIR | kill SESSION | viewers
       amux setup | uninstall | version
       amux integrations             show the coding agent integrations
       amux integrations install     install them, as the first setup does
       amux integrations uninstall   remove them
       amux claude-hook              run by Claude Code when a conversation starts
"""
let testedZmxVersion = "1.0.2"

func fail(_ message: String, status: Int32 = 1) -> Never {
    fputs("amux: \(message)\n", stderr)
    exit(status)
}

/// Wrong arguments: the usage alone, without the "amux:" prefix that would misalign it.
func usageError() -> Never {
    fputs(usage + "\n", stderr)
    exit(2)
}

func zmxVersion(_ zmx: String) -> String? {
    let output = (try? Subprocess.capture(zmx, ["version"])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return output.split(separator: "\n").first?.split(whereSeparator: \.isWhitespace).last.map(String.init)
}

/// Sessions this zmx cannot reach keep running, out of sight: typically started by another zmx
/// version. Say so, and which zmx started them, rather than show a sidebar without them.
func warnUnreachableSessions(_ zmx: String) {
    let listed = (try? Subprocess.capture(zmx, ["list"])).map { ZmxList.parse(String(decoding: $0, as: UTF8.self)) } ?? []
    let unreachable = listed.filter { Naming.isSessionName($0.name) && $0.unreachable }
    guard !unreachable.isEmpty else { return }
    let processes = (try? Subprocess.capture("/bin/ps", ["-axo", "args="])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    let others = ZmxList.sessionStarters(processes: processes).subtracting([zmx])
        .filter { FileManager.default.isExecutableFile(atPath: $0) }.sorted()
    var message = "amux: \(unreachable.count) sessions cannot be reached with zmx \(zmxVersion(zmx) ?? "?") (\(zmx)): "
        + "another zmx started them. They keep running.\n"
    if let other = others.first { message += "amux: to see them again, run: AMUX_ZMX='\(other)' amux setup\n" }
    message += "amux: or restart the Mac: amux recreates them with this zmx.\n"
    fputs(message, stderr)
}

let integrationsMarker = HostRPC.support.appendingPathComponent("integrations-installed")

/// First use, moved or replaced binary: (re)configure the background service. Isolated runs
/// (AMUX_SUPPORT_DIR) never touch launchd. Messages go to stderr, never into command output.
/// The very first setup also installs the agent integrations: returns their report, which it
/// prints unless `announce` is false.
@discardableResult
func ensureSetup(force: Bool = false, announce: Bool = true) -> String? {
    guard !Installation.isIsolated else { return nil }
    let zmx: String
    do { zmx = try Installation.requireZmx() } catch { fail(error.localizedDescription) }
    do {
        let outcome = try Setup.live(zmx: zmx).ensure(force: force)
        switch outcome {
        case .unchanged:
            if force { fputs("amux: already set up: \(Installation.launchPath().path) host, zmx \(zmx)\n", stderr) }
        case .configured:
            fputs("amux: background service set up: \(Installation.launchPath().path) host, zmx \(zmx)\n", stderr)
            if let version = zmxVersion(zmx), version != testedZmxVersion {
                fputs("amux: warning: zmx \(version) found; amux is tested with zmx \(testedZmxVersion)\n", stderr)
            }
        case .restarted:
            fputs("amux: background service restarted on amux \(Installation.version)\n", stderr)
        case .ownedBy(let other):
            fputs("amux: the background service runs \(other); run amux setup to use this copy instead\n", stderr)
        }
        if force || outcome == .configured || outcome == .restarted { warnUnreachableSessions(zmx) }
    } catch { fail(error.localizedDescription) }
    guard let changes = Integrations.live().installOnce(marker: integrationsMarker) else { return nil }
    let report = "amux: set up to resume coding agents (amux integrations uninstall undoes it):\n" + Integrations.report(changes)
    if announce { fputs(report + "\n", stderr) }
    return report
}

/// Before a view replaces the screen: something to read first.
func pause(_ text: String) {
    fputs(text + "\nPress Return to continue. ", stderr)
    _ = readLine()
}

/// `amux` typed inside a session shown by amux: this tab already is an amux tab; open the sidebar.
func openSidebar(inside session: String) -> Never {
    ensureSetup()
    let viewers = (try? HostConnection.callWhenReady(RPCRequest(action: .viewerList)))
        .flatMap { try? JSONDecoder().decode([ViewerConnection].self, from: Data($0.output.utf8)) } ?? []
    guard viewers.contains(where: { $0.active && $0.session == session }) else {
        fail("this terminal is already inside session \(session), outside amux. Run amux in a new terminal tab.")
    }
    do { try SidebarLauncher.launch() } catch { fail(error.localizedDescription) }
    fputs("amux: this tab already shows amux session \(session); the sidebar switches it.\n", stderr)
    exit(0)
}

/// `amux`, `amux view [--session S]`: this terminal tab becomes a viewer. `--remote CLIENT` is
/// what `amux remote` runs here from CLIENT: that access point's tab, never this Mac's own.
@MainActor
func runViewer(_ arguments: [String]) -> Never {
    let environment = ProcessInfo.processInfo.environment
    let explicitView = arguments.first == "view"
    var options = Array(arguments.dropFirst(explicitView ? 1 : 0))
    var session: String?, client: String?
    while options.count >= 2 {
        switch (options[0], options[1]) {
        case ("--session", let value) where Naming.isSessionName(value): session = value
        case ("--remote", let value) where Remote.clientName(value) == value: client = value
        default: usageError()
        }
        options.removeFirst(2)
    }
    guard options.isEmpty, explicitView || (session == nil && client == nil) else { usageError() }
    let base: String
    if let client {
        base = Remote.viewerName(client: client)
    } else if let ssh = environment["SSH_CONNECTION"], let name = Remote.viewerName(sshConnection: ssh) {
        base = name // Typed in an SSH session: a window would open on this Mac's screen, not the user's.
        fputs("amux: no sidebar over SSH. From your Mac, run: amux remote \(ProcessInfo.processInfo.hostName)\n", stderr)
    } else {
        base = Naming.mainViewer
    }
    let name = session == nil ? base
        : base == Naming.mainViewer ? Naming.secondaryViewerName(pid: getpid()) : "\(base)-\(getpid())"
    let openPanel = !explicitView && base == Naming.mainViewer
    // Inside a session, a viewer would show sessions within a session, possibly its own.
    if let inside = environment["AMUX_SESSION"] ?? environment["ZMX_SESSION"], !inside.isEmpty {
        guard openPanel else { fail("this terminal is already inside session \(inside). Run it in a new terminal tab.") }
        openSidebar(inside: inside)
    }
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
        fail("run amux in a terminal tab (amux panel opens the sidebar alone)", status: 2)
    }
    guard ForegroundTerminal.ownsInput() else { fail("run amux in the foreground. Use fg to resume a suspended job.") }
    if let report = ensureSetup(announce: false) { pause(report) }
    Viewer.run(name: name, openPanel: openPanel, session: session)
}

func request(_ arguments: [String]) -> RPCRequest {
    switch (arguments.first, arguments.count) {
    case ("list", 1): return RPCRequest(action: .list)
    case ("viewers", 1): return RPCRequest(action: .viewerList)
    case ("create", 2):
        return RPCRequest(action: .create, name: Naming.newSessionName(), cwd: URL(fileURLWithPath: arguments[1]).standardizedFileURL.path)
    case ("kill", 2): return RPCRequest(action: .kill, name: arguments[1])
    default: usageError()
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case nil, "view":
    runViewer(arguments)
case "remote" where arguments.count >= 2:
    runRemote(Array(arguments.dropFirst()))
case "remote-endpoint" where arguments.count == 1:
    let notice = ensureSetup(announce: false)
    do { _ = try HostConnection.callWhenReady(RPCRequest(action: .list)) } catch { fail(error.localizedDescription) }
    let endpoint = Remote.Endpoint(version: Installation.version, socket: HostRPC.socketPath, notice: notice)
    print(String(decoding: try! JSONEncoder().encode(endpoint), as: UTF8.self))
case "host" where arguments.count == 1:
    HostServer.run()
case "sidebar" where arguments.count == 1:
    SidebarApp.run()
case "claude-hook" where arguments.count == 1:
    ClaudeHook.run()
case "integrations" where arguments.count <= 2:
    guard !Installation.isIsolated else { fail("integrations is disabled with AMUX_SUPPORT_DIR") }
    let integrations = Integrations.live()
    switch arguments.dropFirst().first {
    case nil: print(Integrations.report(integrations.status()))
    case "install":
        print(Integrations.report(integrations.install()))
        FileManager.default.createFile(atPath: integrationsMarker.path, contents: Data())
    case "uninstall": print(Integrations.report(integrations.uninstall(), uninstalling: true))
    default: usageError()
    }
case "panel" where arguments.count == 1:
    ensureSetup()
    do { try SidebarLauncher.launch() } catch { fail(error.localizedDescription) }
case "setup" where arguments.count == 1:
    guard !Installation.isIsolated else { fail("setup is disabled with AMUX_SUPPORT_DIR") }
    ensureSetup(force: true)
case "uninstall" where arguments.count == 1:
    guard !Installation.isIsolated else { fail("uninstall is disabled with AMUX_SUPPORT_DIR") }
    do {
        let setup = Setup.live(zmx: Installation.zmx() ?? "")
        guard try setup.uninstall() else { fail("the background service does not run this copy (\(setup.installedProgram() ?? "none"))") }
        print("amux: agent integrations:\n" + Integrations.report(Integrations.live().uninstall(), uninstalling: true))
        try? FileManager.default.removeItem(at: integrationsMarker)
        print("""
        amux: background service removed. Kept: \(HostRPC.support.path) (sessions list, history, settings).
        amux: sessions still running continue until they exit. To finish: rm \(Installation.executable.path)
        """)
    } catch { fail(error.localizedDescription) }
case "help", "--help", "-h":
    print(usage)
case "version" where arguments.count == 1:
    print("amux \(Installation.version)")
    if let zmx = Installation.zmx() { print("zmx \(zmxVersion(zmx) ?? "?") (\(zmx))") }
    else { print("zmx not found: brew install neurosnap/tap/zmx") }
case "list", "create", "kill", "viewers":
    let command = request(arguments)
    ensureSetup()
    do {
        _ = try HostConnection.callWhenReady(RPCRequest(action: .viewerList)) // Start the host if needed.
        print(try HostRPC.call(command).output, terminator: "")
    } catch { fail(error.localizedDescription) }
default:
    usageError()
}
