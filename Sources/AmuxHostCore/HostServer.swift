import Foundation
import Darwin
import os
import AmuxProtocol

nonisolated(unsafe) private var terminationSignalWriteFD: Int32 = -1
/// A plain function: a closure written in @MainActor code would check its isolation in the handler.
private func signalTermination(_: Int32) {
    var byte: UInt8 = 1
    _ = Darwin.write(terminationSignalWriteFD, &byte, 1)
}
private let logger = Logger(subsystem: "co.dbrll.amux", category: "host")

/// `amux host`: the background service launchd keeps running. One per support directory.
public enum HostServer {
    @MainActor
    public static func run() -> Never {
        _ = Installation.identity // Fix it now: the file may be replaced while we run.
        // Socket-level SO_NOSIGPIPE is also set; ignore SIGPIPE process-wide so a vanished
        // client is an error, never host termination.
        _ = signal(SIGPIPE, SIG_IGN)
        let support = HostRPC.support
        let host: SessionHost
        do {
            let environment = SessionEnvironment.detect()
            host = try SessionHost(.init(support: support, zmx: ZmxCommand(path: try Installation.requireZmx(), session: environment), session: environment))
        } catch {
            fputs("amux host: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        let hostLock = open(support.appendingPathComponent("host.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard hostLock >= 0, flock(hostLock, LOCK_EX | LOCK_NB) == 0 else {
            fputs("amux host: another host is already running\n", stderr)
            exit(1)
        }
        unlink(HostRPC.socketPath)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { fatalError("socket failed: \(String(cString: strerror(errno)))") }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        guard case (var address, let addressLength)? = HostRPC.socketAddress(HostRPC.socketPath) else { fatalError("socket path too long") }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, addressLength) }
        }
        guard bound == 0, listen(server, 32) == 0 else { fatalError("bind/listen failed: \(String(cString: strerror(errno)))") }
        chmod(HostRPC.socketPath, 0o600)

        var signalPipe: [Int32] = [0, 0]
        guard Darwin.pipe(&signalPipe) == 0 else { fatalError("signal pipe failed") }
        let signalReadFD = signalPipe[0], signalWriteFD = signalPipe[1]
        _ = fcntl(signalReadFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(signalWriteFD, F_SETFD, FD_CLOEXEC)
        terminationSignalWriteFD = signalWriteFD
        _ = signal(SIGTERM, signalTermination)

        logger.info("host ready socket=\(HostRPC.socketPath, privacy: .public) pid=\(getpid()) identity=\(Installation.identity, privacy: .public)")
        host.restoreMissingSessions()

        // Foreground commands only matter for a restart, and SIGTERM takes a final snapshot.
        let commandScanInterval: TimeInterval = 10
        let historyCheckpointInterval: TimeInterval = 15
        var nextCommandScan = Date().addingTimeInterval(2)
        var nextHistoryCheckpoint = Date().addingTimeInterval(historyCheckpointInterval)
        var pendingHistoryCheckpoints: [String] = []
        var stopping = false
        while !stopping {
            var watched = [pollfd(fd: server, events: Int16(POLLIN), revents: 0), pollfd(fd: signalReadFD, events: Int16(POLLIN), revents: 0)]
            let ready = Darwin.poll(&watched, nfds_t(watched.count), pendingHistoryCheckpoints.isEmpty ? 1000 : 0)
            if ready < 0 && errno != EINTR { logger.error("poll failed: \(String(cString: strerror(errno)))"); continue }
            if watched[1].revents != 0 { stopping = true; continue }
            if watched[0].revents != 0 {
                let fd = accept(server, nil, nil)
                if fd >= 0 { serve(fd, host: host); close(fd) }
            }
            let now = Date()
            if now >= nextCommandScan {
                timed("session scan") { host.syncActiveSessions(captureForeground: true, pruneVanished: true) }
                nextCommandScan = now.addingTimeInterval(commandScanInterval)
            }
            if now >= nextHistoryCheckpoint {
                if pendingHistoryCheckpoints.isEmpty { pendingHistoryCheckpoints = host.liveSessionNames() }
                nextHistoryCheckpoint = now.addingTimeInterval(historyCheckpointInterval)
            }
            // One checkpoint per iteration, so requests are served between subprocesses.
            if !pendingHistoryCheckpoints.isEmpty {
                let name = pendingHistoryCheckpoints.removeFirst()
                timed("history checkpoint \(name)") { host.checkpointHistory(name) }
            }
        }
        logger.info("SIGTERM received; writing final session checkpoints")
        host.shutdown()
        _ = signal(SIGTERM, SIG_DFL)
        terminationSignalWriteFD = -1
        close(server)
        close(signalReadFD); close(signalWriteFD)
        logger.info("host shutdown complete")
        exit(0)
    }

    /// Every request waits for what runs before it: say what took long.
    private static func timed(_ label: String, _ work: () throws -> Void) rethrows {
        let start = Date()
        defer {
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 1 { logger.notice("slow \(label, privacy: .public) elapsed_ms=\(Int(elapsed * 1000))") }
        }
        try work()
    }

    private static func readRequest(_ fd: Int32) -> Data {
        var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while data.count < 1_048_576 {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count <= 0 { break }
            data.append(contentsOf: bytes[..<count])
            if data.contains(0x0A) { break }
        }
        return data
    }

    private static func sendReply(_ reply: RPCReply, to fd: Int32) {
        guard var response = try? JSONEncoder().encode(reply) else { return }
        response.append(0x0A)
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { return } // Disconnected/timed-out clients must not kill the host.
                offset += count
            }
        }
    }

    private static func serve(_ fd: Int32, host: SessionHost) {
        HostRPC.configure(socket: fd)
        let data = readRequest(fd)
        do {
            guard let end = data.firstIndex(of: 0x0A) else { throw HostError("request must be newline-delimited JSON") }
            let request = try JSONDecoder().decode(RPCRequest.self, from: data[..<end])
            var output = ""
            try timed("request \(request.action.rawValue)") { output = try host.handle(request) }
            sendReply(RPCReply(ok: true, output: output), to: fd)
        } catch {
            logger.error("request failed: \(error.localizedDescription, privacy: .public)")
            sendReply(RPCReply(ok: false, output: "", error: error.localizedDescription, code: (error as? HostError)?.code), to: fd)
        }
    }
}
