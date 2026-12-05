import Foundation
import Darwin

/// amux is a single executable; zmx is an external dependency.
public enum Installation {
    public static let version = "0.2.2"
    public static let hostLabel = "co.dbrll.amux.host"
    public static let zmxInstallHint = "zmx is required. Install it with: brew install neurosnap/tap/zmx"

    /// This executable, symlinks resolved.
    public static let executable: URL = {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }()

    /// What launchd runs. For Homebrew, its `opt` link rather than the versioned Cellar folder:
    /// the link survives upgrades, which then only restart the host on the new binary.
    public static func launchPath(for executable: URL = executable,
                                  resolve: (URL) -> URL = { $0.resolvingSymlinksInPath() }) -> URL {
        let path = executable.path
        guard let range = path.range(of: "/Cellar/amux/[^/]+/bin/amux$", options: .regularExpression) else { return executable }
        let link = URL(fileURLWithPath: path[..<range.lowerBound] + "/opt/amux/bin/amux")
        return resolve(link) == executable ? link : executable
    }

    /// Which build of which file this process runs, taken at startup: a host started from a file
    /// that has since been replaced reports an identity the new file no longer has.
    public static let identity: String = {
        var info = stat()
        guard stat(executable.path, &info) == 0 else { return version }
        return "\(version)/\(info.st_ino)-\(info.st_mtimespec.tv_sec)-\(info.st_size)"
    }()

    /// Without `AMUX_SUPPORT_DIR`, the real installation: launchd integration is allowed.
    public static var isIsolated: Bool { ProcessInfo.processInfo.environment["AMUX_SUPPORT_DIR"] != nil }

    public static var launchAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(hostLabel).plist")
    }

    /// The zmx the installed host was set up with: viewers must use the same one, since sessions
    /// started by one zmx version may not be reachable from another. Also kept with the data,
    /// so that it outlives `amux uninstall` and a reinstall picks the same one.
    public static var configuredZmx: String? {
        guard !isIsolated else { return nil }
        if let data = try? Data(contentsOf: launchAgent),
           let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let zmx = (job["EnvironmentVariables"] as? [String: String])?["AMUX_ZMX"] { return zmx }
        return recordedZmx(in: HostRPC.support)
    }

    public static func zmxRecord(in support: URL) -> URL { support.appendingPathComponent("zmx") }

    public static func recordedZmx(in support: URL) -> String? {
        (try? String(contentsOf: zmxRecord(in: support), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// `AMUX_ZMX`, then the zmx of the installed host, then the PATH, then Homebrew's locations:
    /// launchd gives the host a PATH without them.
    public static func zmx(environment: [String: String] = ProcessInfo.processInfo.environment,
                           configured: String? = configuredZmx,
                           isExecutable: (String) -> Bool = { access($0, X_OK) == 0 }) -> String? {
        if let explicit = environment["AMUX_ZMX"], explicit.hasPrefix("/") { return isExecutable(explicit) ? explicit : nil }
        if let configured, configured.hasPrefix("/"), isExecutable(configured) { return configured }
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return (path + ["/opt/homebrew/bin", "/usr/local/bin"]).map { $0 + "/zmx" }.first(where: isExecutable)
    }

    public static func requireZmx() throws -> String {
        guard let path = zmx() else { throw NSError(domain: "AMUX", code: 2, userInfo: [NSLocalizedDescriptionKey: zmxInstallHint]) }
        return path
    }
}

public enum SidebarLauncher {
    /// Start `amux sidebar` in its own session, detached from the terminal: closing the tab or
    /// Ctrl-C does not reach it. If one is already running, the new process brings it forward
    /// and exits. The caller must reap the returned child (or exit).
    @discardableResult
    public static func launch(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> pid_t {
        let path = Installation.executable.path
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
        }
        let arguments = [path, "sidebar"].map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, path, &actions, &attributes, arguments, variables)
        guard result == 0 else {
            throw NSError(domain: "AMUX", code: Int(result), userInfo: [NSLocalizedDescriptionKey: "could not start the sidebar: \(String(cString: strerror(result)))"])
        }
        return child
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
