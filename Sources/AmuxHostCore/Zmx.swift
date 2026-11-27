import Foundation
import AmuxProtocol

/// Session backend operations used by the host. Tests substitute an in-memory fake.
public protocol ZmxBackend {
    func listText() throws -> String
    /// Create a detached session whose root process is `command`: when it exits, the session ends.
    @discardableResult func run(_ name: String, command: [String], cwd: String) throws -> String
    func send(_ name: String, text: String) throws
    @discardableResult func kill(_ name: String) throws -> String
    func history(_ name: String) throws -> Data
}

extension ZmxBackend {
    public func list() throws -> [ZmxSession] { ZmxList.parse(try listText()) }
}

public struct ZmxCommand: ZmxBackend {
    public var path: String
    public var session: SessionEnvironment

    public init(path: String, session: SessionEnvironment) { self.path = path; self.session = session }

    private func execute(_ arguments: [String], cwd: String? = nil, sessionName: String? = nil) throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        environment["SHELL"] = session.shell
        environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        environment["USER"] = NSUserName()
        environment["LANG"] = session.lang
        environment["ZMX_TRACK_ENV"] = "SHELL,LANG,HOME,USER,AMUX_SESSION"
        if let sessionName { environment["AMUX_SESSION"] = sessionName }
        return try Subprocess.capture(path, arguments, environment: environment, cwd: cwd)
    }

    public func listText() throws -> String { String(decoding: try execute(["list"]), as: UTF8.self) }
    public func run(_ name: String, command: [String], cwd: String) throws -> String {
        // zmx starts its own shell and types the command into it as a task. `exec` makes the
        // command replace that shell; otherwise `exit` would land in a stray outer shell.
        String(decoding: try execute(["run", name, "-d", "exec"] + command, cwd: cwd, sessionName: name), as: UTF8.self)
    }
    public func send(_ name: String, text: String) throws { _ = try execute(["send", name, text], sessionName: name) }
    public func kill(_ name: String) throws -> String { String(decoding: try execute(["kill", name]), as: UTF8.self) }
    /// A transcript, not a terminal snapshot: no cursor positions or modes.
    public func history(_ name: String) throws -> Data { try execute(["history", name]) }
}
