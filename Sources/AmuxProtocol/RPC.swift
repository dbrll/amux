import Foundation
import Darwin

/// Wire values are kept stable so a running host and a freshly installed client interoperate.
public enum RPCAction: String, Codable, Sendable, CaseIterable {
    case list, create, kill
    /// The host's `Installation.identity`, to detect a host still running a replaced binary.
    case identity
    case viewerRegister = "viewer-register"
    case viewerPoll = "viewer-poll"
    case viewerUnregister = "viewer-unregister"
    case viewerSelect = "viewer-select"
    case viewerList = "viewer-list"
    /// The sidebar was quit: its tab stops at its next poll.
    case viewerClose = "viewer-close"
    /// Project order and names: the environment's, shared by its local and remote sidebars.
    case sidebarLoad = "sidebar-load"
    case sidebarSave = "sidebar-save"

    /// Only these may be repeated after a dropped reply; create/kill/select never are.
    public var isIdempotent: Bool { [.list, .identity, .viewerRegister, .viewerPoll, .viewerList, .sidebarLoad].contains(self) }
}

public struct RPCRequest: Codable {
    public var action: RPCAction
    public var name: String?
    public var cwd: String?
    public var viewer: String?
    public var session: String?
    public var project: String?
    public var pid: Int32?
    public var terminal: TerminalApplication?
    /// The sidebar state to save, as JSON.
    public var state: String?

    public init(action: RPCAction, name: String? = nil, cwd: String? = nil, viewer: String? = nil,
                session: String? = nil, project: String? = nil, pid: Int32? = nil, terminal: TerminalApplication? = nil,
                state: String? = nil) {
        self.action = action; self.name = name; self.cwd = cwd; self.viewer = viewer
        self.session = session; self.project = project; self.pid = pid; self.terminal = terminal; self.state = state
    }
}

/// A failure reported by the host, as opposed to a transport failure (NSError, domain "amux").
public struct HostError: LocalizedError, Equatable {
    public enum Code: String, Codable, Sendable {
        case viewerReplaced = "viewer-replaced"
        case viewerClosed = "viewer-closed"
    }
    public var code: Code?
    public var message: String
    public init(_ message: String, code: Code? = nil) { self.message = message; self.code = code }
    public var errorDescription: String? { message }
}

public struct RPCReply: Codable {
    public var ok: Bool
    public var output: String
    public var error: String?
    public var code: HostError.Code?
    public init(ok: Bool, output: String, error: String? = nil, code: HostError.Code? = nil) {
        self.ok = ok; self.output = output; self.error = error; self.code = code
    }

    private enum CodingKeys: String, CodingKey { case ok, output, error, code }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ok = try values.decode(Bool.self, forKey: .ok)
        output = try values.decode(String.self, forKey: .output)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        // An unknown code from a newer host must not make the whole reply unreadable.
        code = (try? values.decodeIfPresent(String.self, forKey: .code)).flatMap { $0.flatMap(HostError.Code.init) }
    }
}

public struct ViewerState: Codable, Sendable {
    public var name: String
    public var session: String?
    public var project: String?
    public var generation: Int
    public var pid: Int32?
    public var terminal: TerminalApplication?
    public init(name: String, session: String?, project: String?, generation: Int, pid: Int32? = nil, terminal: TerminalApplication? = nil) {
        self.name = name; self.session = session; self.project = project; self.generation = generation
        self.pid = pid; self.terminal = terminal
    }
}

/// One row of `viewer-list`.
public struct ViewerConnection: Codable, Equatable, Sendable {
    public var name: String
    public var session: String?
    public var project: String?
    public var active: Bool
    public var pid: Int32?
    public var terminal: TerminalApplication?
    public init(name: String, session: String?, project: String? = nil, active: Bool, pid: Int32? = nil, terminal: TerminalApplication? = nil) {
        self.name = name; self.session = session; self.project = project; self.active = active; self.pid = pid; self.terminal = terminal
    }
}

public enum Naming {
    public static let sessionPrefix = "amux-"
    /// The tab where `amux` was last run. Running it in another tab moves it there.
    public static let mainViewer = "main"
    /// A tab opened on one session from the sidebar; it lives as long as its process.
    public static func secondaryViewerName(pid: Int32) -> String { "view-\(pid)" }
    public static func isSessionName(_ value: String) -> Bool {
        value.range(of: "^amux-[A-Za-z0-9._-]{1,80}$", options: .regularExpression) != nil
    }
    public static func isViewerName(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9._-]{1,48}$", options: .regularExpression) != nil
    }
    public static func newSessionName() -> String { sessionPrefix + UUID().uuidString.lowercased() }
}

public enum HostRPC {
    public static let support: URL = {
        if let path = ProcessInfo.processInfo.environment["AMUX_SUPPORT_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AMUX", isDirectory: true)
    }()
    public static let socketPath = support.appendingPathComponent("host.sock").path

    /// Fill a sockaddr_un for `path`; nil when the path does not fit.
    public static func socketAddress(_ path: String) -> (sockaddr_un, socklen_t)? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for (index, byte) in bytes.enumerated() { destination[index] = CChar(bitPattern: byte) }
            }
        }
        return (address, socklen_t(MemoryLayout<sa_family_t>.size + bytes.count))
    }

    public static func configure(socket fd: Int32, timeout seconds: Int = 2) {
        var noPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// The host serves one request at a time, between its own subprocesses (zmx, ps): it may
    /// answer late, rarely by more than a second. Waiting longer beats failing an action it completes.
    public static let replyTimeout = 10

    public static func call(_ request: RPCRequest) throws -> RPCReply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure("socket", errno) }
        defer { close(fd) }
        configure(socket: fd, timeout: replyTimeout)
        guard case (var address, let length)? = socketAddress(socketPath) else { throw failure("socket path too long", ENAMETOOLONG) }
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        guard connected == 0 else { throw failure("connect host socket", errno) }
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                guard n > 0 else { throw failure("write host socket", errno) }
                sent += n
            }
        }
        var response = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while !response.contains(0x0A) {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n == 0 { break }
            guard n > 0 else { throw failure("read host socket", errno) }
            response.append(contentsOf: buffer[..<n])
            guard response.count <= 1_048_576 else { throw failure("host response too large", EMSGSIZE) }
        }
        guard let newline = response.firstIndex(of: 0x0A) else { throw failure("empty host response", EPROTO) }
        let reply = try JSONDecoder().decode(RPCReply.self, from: response[..<newline])
        guard reply.ok else { throw HostError(reply.error ?? "host request failed", code: reply.code) }
        return reply
    }

    private static func failure(_ message: String, _ code: Int32) -> NSError {
        NSError(domain: "AMUX", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "\(message): \(String(cString: strerror(code)))"])
    }
}
