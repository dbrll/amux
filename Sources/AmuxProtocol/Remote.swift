import Foundation
import CryptoKit
import Darwin

/// `amux remote DEST`: one SSH connection runs `amux view` on DEST in this tab, and forwards
/// DEST's host socket to a local one, for a local sidebar of its own.
public enum Remote {
    /// What `amux remote-endpoint` prints on the remote machine.
    public struct Endpoint: Codable, Equatable {
        public var version: String
        public var socket: String
        /// Said once on DEST, such as the report of its first setup, for the user to read here.
        public var notice: String?
        public init(version: String, socket: String, notice: String? = nil) {
            self.version = version; self.socket = socket; self.notice = notice
        }
    }

    /// An SSH destination as typed: `host`, `user@host`, an address, or a `~/.ssh/config` alias.
    public static func isDestination(_ value: String) -> Bool {
        !value.hasPrefix("-") && value.range(of: "^[A-Za-z0-9._@:%\\[\\]-]{1,253}$", options: .regularExpression) != nil
    }

    /// Short, socket-path friendly name of this Mac, as seen by the remote host.
    public static func clientName(_ host: String = ProcessInfo.processInfo.hostName) -> String {
        let short = host.split(separator: ".").first.map(String.init) ?? host
        let cleaned = String(short.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }.prefix(24))
        return cleaned.isEmpty ? "client" : cleaned
    }

    /// The viewer of an SSH access point: never `main`, which belongs to the remote Mac's own tab.
    public static func viewerName(client: String) -> String { "ssh-\(client)" }

    /// Viewer name of `amux view` typed directly in an SSH session, from SSH_CONNECTION.
    public static func viewerName(sshConnection: String) -> String? {
        guard let address = sshConnection.split(separator: " ").first, !address.isEmpty else { return nil }
        return viewerName(client: clientName(String(address).replacingOccurrences(of: ".", with: "-")))
    }

    /// Local state of one remote environment: forwarded socket, SSH master, sidebar state.
    /// Hashed: Unix socket paths are limited to 104 bytes.
    public static func directory(for destination: String, support: URL = HostRPC.support) -> URL {
        let digest = SHA256.hash(data: Data(destination.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
        return support.appendingPathComponent("remotes/\(digest)", isDirectory: true)
    }

    /// A shell command line for the remote login shell. A non-interactive SSH command does not read
    /// the user's shell profile: look where amux and Homebrew install.
    public static func command(_ arguments: [String]) -> String {
        let quoted = Restoration.shellCommand(arguments: ["amux"] + arguments) ?? "amux"
        return "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec \(quoted)"
    }

    public static var ssh: String {
        ProcessInfo.processInfo.environment["AMUX_SSH"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/usr/bin/ssh"
    }

    /// Options shared by every connection to one destination: they share one authenticated master.
    /// ssh splits `-o` values on spaces, and the path has one ("Application Support"): quote it.
    public static func sshOptions(directory: URL) -> [String] {
        ["-o", "ControlMaster=auto", "-o", "ControlPath=\"\(directory.appendingPathComponent("ssh.sock").path)\"",
         "-o", "ControlPersist=30", "-o", "StreamLocalBindUnlink=yes"]
    }
}

/// Which environment a sidebar shows and which tab it drives. `amux remote` sets it through
/// the environment of the sidebar it starts; a plain `amux sidebar` is the local one.
public struct SidebarIdentity: Equatable {
    public var title: String
    public var viewer: String
    /// The SSH destination of a remote sidebar.
    public var remote: String?
    /// The local tab of a remote viewer, which cannot know it from the remote machine.
    public var terminal: TerminalApplication?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        remote = environment["AMUX_REMOTE"].flatMap { Remote.isDestination($0) ? $0 : nil }
        title = remote ?? "localhost"
        viewer = environment["AMUX_VIEWER"].flatMap { Naming.isViewerName($0) ? $0 : nil } ?? Naming.mainViewer
        terminal = environment["AMUX_TERMINAL"].flatMap { try? JSONDecoder().decode(TerminalApplication.self, from: Data($0.utf8)) }
            .flatMap { $0.isValid ? $0 : nil }
    }

    /// Its own tab and the secondary tabs opened from it; never the tabs of another access point.
    public func owns(_ name: String) -> Bool {
        if viewer == Naming.mainViewer { return name == viewer || name.hasPrefix("view-") }
        return name == viewer || name.hasPrefix(viewer + "-")
    }
}
