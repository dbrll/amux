import AppKit
import Darwin
import AmuxProtocol

@MainActor
public enum TerminalIntegration {
    private static func describe(_ app: NSRunningApplication) -> TerminalApplication? {
        guard !app.isTerminated, app.activationPolicy == .regular, let bundle = app.bundleIdentifier else { return nil }
        let result = TerminalApplication(bundleIdentifier: bundle, pid: app.processIdentifier, name: app.localizedName ?? bundle)
        return result.isValid ? result : nil
    }

    public static func detect(viewerPID: Int32 = getpid(), environment: [String: String] = ProcessInfo.processInfo.environment) -> TerminalApplication? {
        if let data = try? Subprocess.capture("/bin/ps", ["-axo", "pid=,ppid="]) {
            var parents: [Int32: Int32] = [:]
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                if fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]) { parents[pid] = parent }
            }
            for parent in TerminalApplication.ancestorPIDs(of: viewerPID, parents: parents) {
                if let app = NSRunningApplication(processIdentifier: parent), let terminal = describe(app) { return terminal }
            }
        }
        guard var fallback = TerminalApplication.environmentFallback(environment) else { return nil }
        let candidates = NSWorkspace.shared.runningApplications.compactMap { describe($0) }
        if let match = TerminalApplication.activationCandidate(for: fallback, running: candidates) { fallback = match }
        return fallback
    }

    /// Only activates a running application. Does not launch a terminal, create tabs,
    /// execute AppleScript, or change any terminal configuration.
    @discardableResult
    public static func activate(_ advertised: TerminalApplication?, viewerPID: Int32?) -> Bool {
        // The viewer's process ancestry is authoritative; what it advertised is the fallback.
        // The panel's own TERM_PROGRAM must never be used to guess its terminal.
        let actual = viewerPID.flatMap { detect(viewerPID: $0, environment: [:]) } ?? advertised
        let candidates = NSWorkspace.shared.runningApplications.compactMap { describe($0) }
        guard let destination = TerminalApplication.activationCandidate(for: actual, running: candidates),
              let pid = destination.pid, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if #available(macOS 14.0, *) {
            return app.activate(options: [])
        } else {
            return app.activate(options: [.activateIgnoringOtherApps])
        }
    }
}
