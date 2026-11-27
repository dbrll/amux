import Foundation
import AmuxProtocol

/// What amux asks of terminals through AppleScript: find the tab a viewer runs in, bring it
/// forward, open a new tab. macOS asks the user once before allowing it.
public enum TerminalScripting {
    public static let ghostty = "com.mitchellh.ghostty"
    static let iTerm = "com.googlecode.iterm2"
    static let appleTerminal = "com.apple.Terminal"

    static func literal(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The Ghostty surface whose title is `title`: the viewer sets a unique one to find itself.
    static func surfaceLookup(title: String) -> String {
        "tell application id \(literal(ghostty)) to return id of first terminal whose name is \(literal(title))"
    }

    /// Select the tab, raise its window and activate Ghostty.
    static func focus(surface: String) -> String {
        "tell application id \(literal(ghostty)) to focus (first terminal whose id is \(literal(surface)))"
    }

    /// A new tab running `command` (a shell command line) in the given terminal, or in
    /// Terminal.app for terminals without scripting. Terminal.app only opens windows.
    static func newTab(bundle: String, command: String, cwd: String) -> String {
        switch bundle {
        case ghostty:
            return """
            tell application id \(literal(ghostty))
                set configuration to new surface configuration
                set command of configuration to \(literal(command))
                set initial working directory of configuration to \(literal(cwd))
                if (count of windows) > 0 then
                    new tab in front window with configuration configuration
                else
                    new window with configuration configuration
                end if
                activate
            end tell
            """
        case iTerm:
            return """
            tell application id \(literal(iTerm))
                if (count of windows) > 0 then
                    tell current window to create tab with default profile command \(literal(command))
                else
                    create window with default profile command \(literal(command))
                end if
                activate
            end tell
            """
        default:
            return """
            tell application id \(literal(appleTerminal))
                do script \(literal("cd " + (Restoration.shellCommand(arguments: [cwd]) ?? "~") + " && exec " + command))
                activate
            end tell
            """
        }
    }

    /// Terminals `newTab` drives; any other opens Terminal.app.
    public static func scriptable(_ bundle: String?) -> String {
        [ghostty, iTerm].contains(bundle) ? bundle! : appleTerminal
    }

    /// `amux view --session SESSION`, carrying the isolation variables of this process, or for a
    /// remote sidebar `amux remote DEST --session SESSION`, whose support directory is internal.
    public static func viewCommand(session: String, remote: String? = nil, executable: String = Installation.executable.path,
                                   environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let remote { return Restoration.shellCommand(arguments: [executable, "remote", remote, "--session", session]) }
        let carried = ["AMUX_SUPPORT_DIR", "AMUX_ZMX", "ZMX_DIR"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
        let arguments = (carried.isEmpty ? [] : ["/usr/bin/env"] + carried) + [executable, "view", "--session", session]
        return Restoration.shellCommand(arguments: arguments)
    }

    @discardableResult
    static func run(_ script: String, timeout: TimeInterval = 10) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe; process.standardInput = FileHandle.nullDevice
        try process.run()
        // The first use waits for the user's answer to macOS's permission prompt.
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw NSError(domain: "AMUXTerminal", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: output.isEmpty ? "the terminal did not respond" : output])
        }
        return output
    }

    /// The Ghostty surface of this tab: give it a unique title, then ask Ghostty which one has it.
    /// Nil outside Ghostty, or when scripting is refused.
    public static func findOwnSurface(write: (String) -> Void) -> String? {
        let title = "amux-\(UUID().uuidString.lowercased())"
        write("\u{1B}]2;\(title)\u{7}")
        for _ in 0..<10 { // Ghostty applies titles asynchronously.
            usleep(50_000)
            if let surface = try? run(surfaceLookup(title: title), timeout: 30), TerminalApplication.isSurface(surface) {
                return surface
            }
        }
        return nil
    }

    public static func focus(_ terminal: TerminalApplication) -> Bool {
        guard terminal.bundleIdentifier == ghostty, let surface = terminal.surface else { return false }
        return (try? run(focus(surface: surface))) != nil
    }

    public static func openTab(session: String, cwd: String, remote: String? = nil, in bundle: String?) throws {
        guard let command = viewCommand(session: session, remote: remote) else { throw NSError(domain: "AMUXTerminal", code: 1) }
        // A remote project path does not exist on this Mac.
        try run(newTab(bundle: scriptable(bundle), command: command, cwd: remote == nil ? cwd : NSHomeDirectory()), timeout: 60)
    }
}
