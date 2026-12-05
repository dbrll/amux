import Foundation
import Darwin
import AmuxProtocol

/// Self-configuration of the per-user background service: `amux` can be copied anywhere and
/// sets itself up on first use. Idempotent and cheap when nothing changed.
public struct Setup {
    public enum Outcome: Equatable {
        case unchanged
        /// The LaunchAgent was written or loaded.
        case configured
        /// The host still ran a binary since replaced.
        case restarted
        /// Another existing copy of amux owns the service; `amux setup` takes it over.
        case ownedBy(String)
    }

    public var home: URL
    public var executable: URL
    public var zmx: String
    public var identity: String
    public var launchctl: ([String]) -> (status: Int32, output: String)
    /// Identity reported by the running host; nil when it does not answer.
    public var hostIdentity: () -> String?
    public var waitForHost: () throws -> Void
    public var processExists: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }
    public var stopTimeout: TimeInterval = 30

    public init(home: URL, executable: URL, zmx: String, identity: String,
                launchctl: @escaping ([String]) -> (status: Int32, output: String),
                hostIdentity: @escaping () -> String?, waitForHost: @escaping () throws -> Void) {
        self.home = home; self.executable = executable; self.zmx = zmx; self.identity = identity
        self.launchctl = launchctl; self.hostIdentity = hostIdentity; self.waitForHost = waitForHost
    }

    /// The real one: this executable (Homebrew's stable link to it), launchd, the user's home.
    public static func live(zmx: String) -> Setup {
        Setup(home: FileManager.default.homeDirectoryForCurrentUser, executable: Installation.launchPath(), zmx: zmx,
              identity: Installation.identity, launchctl: runLaunchctl,
              hostIdentity: { try? HostRPC.call(RPCRequest(action: .identity)).output },
              waitForHost: { _ = try HostConnection.callWhenReady(RPCRequest(action: .list)) })
    }

    var plist: URL { home.appendingPathComponent("Library/LaunchAgents/\(Installation.hostLabel).plist") }
    var support: URL { home.appendingPathComponent("Library/Application Support/AMUX") }
    private var service: String { "gui/\(getuid())/\(Installation.hostLabel)" }

    public func job() -> [String: Any] {
        ["Label": Installation.hostLabel,
         "ProgramArguments": [executable.path, "host"],
         // launchd's PATH has no Homebrew: give the host the zmx found from the terminal.
         "EnvironmentVariables": ["AMUX_ZMX": zmx],
         "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 30, "ExitTimeOut": 30,
         "StandardOutPath": support.appendingPathComponent("host.stdout.log").path,
         "StandardErrorPath": support.appendingPathComponent("host.stderr.log").path]
    }

    private func installedJob() -> [String: Any]? {
        (try? Data(contentsOf: plist)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }

    /// The executable the installed LaunchAgent runs.
    public func installedProgram() -> String? { (installedJob()?["ProgramArguments"] as? [String])?.first }

    private var isLoaded: Bool { launchctl(["print", service]).status == 0 }

    /// `force` (`amux setup`) takes the service over from another copy.
    public func ensure(force: Bool = false) throws -> Outcome {
        if !force, let program = installedProgram(), program != executable.path,
           FileManager.default.isExecutableFile(atPath: program) {
            return .ownedBy(program)
        }
        let outcome: Outcome
        if installedJob().map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: job()) }) ?? true {
            try stop()
            try write()
            try start()
            outcome = .configured
        } else if !isLoaded {
            try start()
            outcome = .configured
        } else if hostIdentity() != identity {
            try stop()
            try start()
            outcome = .restarted
        } else {
            outcome = .unchanged
        }
        try recordZmx()
        if outcome != .unchanged { try waitForHost() }
        return outcome
    }

    /// Remove the service if it is ours. Sessions keep running; data is kept.
    public func uninstall() throws -> Bool {
        guard installedProgram() == executable.path else { return false }
        try stop()
        try FileManager.default.removeItem(at: plist)
        return true
    }

    /// Unload the host and wait for it to exit: it writes its final checkpoints on SIGTERM.
    private func stop() throws {
        let state = launchctl(["print", service])
        guard state.status == 0 else { return }
        let pid = state.output.split(separator: "\n").lazy.compactMap { line -> Int32? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count == 3 && fields[0] == "pid" && fields[1] == "=" ? Int32(fields[2]) : nil
        }.first
        let result = launchctl(["bootout", service])
        guard result.status == 0 else { throw failure("could not stop the amux host: \(result.output)") }
        guard let pid else { return }
        let deadline = Date().addingTimeInterval(stopTimeout)
        while processExists(pid) {
            guard Date() < deadline else { throw failure("the previous amux host did not stop") }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func start() throws {
        let result = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        guard result.status == 0 else { throw failure("could not start the amux host: \(result.output)") }
    }

    private func write() throws {
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PropertyListSerialization.data(fromPropertyList: job(), format: .xml, options: 0).write(to: plist, options: .atomic)
    }

    /// Kept with the data, so it outlives the LaunchAgent and `amux uninstall`: a reinstall,
    /// with Homebrew or by hand, keeps reaching the running sessions.
    private func recordZmx() throws {
        guard Installation.recordedZmx(in: support) != zmx else { return }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data((zmx + "\n").utf8).write(to: Installation.zmxRecord(in: support), options: .atomic)
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "AMUXSetup", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func runLaunchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe; process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "launchctl could not run") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
