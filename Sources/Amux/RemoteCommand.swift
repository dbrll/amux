import Foundation
import Darwin
import AmuxProtocol
import AmuxTerminal

/// `amux remote DEST [--session S]`: this tab shows DEST's sessions through one SSH connection,
/// and a local sidebar titled DEST switches them. DEST's own amux tab, if any, is left alone.
@MainActor
func runRemote(_ arguments: [String]) -> Never {
    guard let destination = arguments.first, Remote.isDestination(destination) else { usageError() }
    let session: String?
    switch Array(arguments.dropFirst()) {
    case []: session = nil
    case let rest where rest.count == 2 && rest[0] == "--session" && Naming.isSessionName(rest[1]): session = rest[1]
    default: usageError()
    }
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else { fail("run amux remote in a terminal tab", status: 2) }
    let environment = ProcessInfo.processInfo.environment
    if let inside = environment["AMUX_SESSION"] ?? environment["ZMX_SESSION"], !inside.isEmpty {
        fail("this terminal is already inside session \(inside). Run amux remote in a new terminal tab.")
    }

    let directory = Remote.directory(for: destination)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data((destination + "\n").utf8).write(to: directory.appendingPathComponent("destination"))
    } catch { fail(error.localizedDescription) }
    let options = Remote.sshOptions(directory: directory)

    // Also opens the SSH master the session below reuses: one authentication.
    let endpoint: Remote.Endpoint
    do { endpoint = try remoteEndpoint(destination, options: options) } catch { fail(error.localizedDescription) }
    guard endpoint.version == Installation.version else {
        fail("\(destination) runs amux \(endpoint.version) and this Mac amux \(Installation.version). Install the same version on both.")
    }
    if let notice = endpoint.notice { pause("On \(destination):\n" + notice) }

    let client = Remote.clientName()
    if session == nil {
        var sidebar = environment
        sidebar["AMUX_SUPPORT_DIR"] = directory.path // Its socket is the forwarded one; its state is DEST's.
        sidebar["AMUX_REMOTE"] = destination
        sidebar["AMUX_VIEWER"] = Remote.viewerName(client: client)
        if let terminal = localTerminal(), let json = try? JSONEncoder().encode(terminal) {
            sidebar["AMUX_TERMINAL"] = String(decoding: json, as: UTF8.self)
        }
        do { try SidebarLauncher.launch(environment: sidebar) } catch { fputs("amux: \(error.localizedDescription)\n", stderr) }
    }

    let socket = directory.appendingPathComponent("host.sock").path
    let view = ["view", "--remote", client] + (session.map { ["--session", $0] } ?? [])
    let argv = [Remote.ssh] + options + ["-t", "-L", "\(socket):\(endpoint.socket)", "--", destination, Remote.command(view)]
    let values = argv.map { strdup($0) } + [nil]
    execv(Remote.ssh, values)
    fail("could not run \(Remote.ssh): \(String(cString: strerror(errno)))")
}

/// `amux remote-endpoint` on DEST: sets DEST up if needed and says where its host listens.
/// Spawned in this process group, with the terminal: ssh may ask for a password or to accept
/// DEST's host key. (Foundation's Process puts it in a background group, where it is stopped.)
private func remoteEndpoint(_ destination: String, options: [String]) throws -> Remote.Endpoint {
    var pipe: [Int32] = [0, 0]
    guard Darwin.pipe(&pipe) == 0 else { throw failure("pipe failed: \(String(cString: strerror(errno)))") }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, pipe[1], STDOUT_FILENO) // stdin and stderr stay on the terminal.
    posix_spawn_file_actions_addclose(&actions, pipe[0])
    posix_spawn_file_actions_addclose(&actions, pipe[1])
    let argv = [Remote.ssh] + options + ["--", destination, Remote.command(["remote-endpoint"])]
    let values = argv.map { strdup($0) } + [nil]
    defer { values.forEach { free($0) } }
    var child: pid_t = 0
    let spawned = posix_spawn(&child, Remote.ssh, &actions, nil, values, environ)
    close(pipe[1])
    guard spawned == 0 else { close(pipe[0]); throw failure("could not run \(Remote.ssh): \(String(cString: strerror(spawned)))") }
    let data = FileHandle(fileDescriptor: pipe[0], closeOnDealloc: true).readDataToEndOfFile()
    var status: Int32 = 0
    while waitpid(child, &status, 0) < 0 && errno == EINTR {}
    let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    if code == 127 {
        throw failure("amux is not installed on \(destination). Copy it to ~/.local/bin there, then run amux once.")
    }
    guard code == 0, let endpoint = try? JSONDecoder().decode(Remote.Endpoint.self, from: Data(line.utf8)) else {
        throw failure("could not reach amux on \(destination) (ssh exited \(code)).")
    }
    return endpoint
}

/// This tab, so the remote sidebar can bring it forward.
@MainActor private func localTerminal() -> TerminalApplication? {
    var terminal = TerminalIntegration.detect()
    if terminal?.bundleIdentifier == TerminalScripting.ghostty, !Installation.isIsolated {
        terminal?.surface = TerminalScripting.findOwnSurface { try? FileHandle.standardOutput.write(contentsOf: Data($0.utf8)) }
    }
    return terminal
}

private func failure(_ message: String) -> NSError {
    NSError(domain: "AMUX", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
