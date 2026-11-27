import Foundation

public struct TerminalApplication: Codable, Equatable, Sendable {
    public var bundleIdentifier: String
    public var pid: Int32?
    public var name: String
    /// The terminal's own ID for the tab (a Ghostty surface), to bring that very tab forward.
    public var surface: String?

    public init(bundleIdentifier: String, pid: Int32? = nil, name: String, surface: String? = nil) {
        self.bundleIdentifier = bundleIdentifier; self.pid = pid; self.name = name; self.surface = surface
    }

    public static func isSurface(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil
    }

    public var isValid: Bool {
        bundleIdentifier.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{1,254}$", options: .regularExpression) != nil &&
            (surface.map(Self.isSurface) ?? true) &&
            (pid == nil || pid! > 1) && !name.isEmpty && name.utf8.count <= 512 &&
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public static func ancestorPIDs(of pid: Int32, parents: [Int32: Int32]) -> [Int32] {
        var seen: Set<Int32> = [pid], result: [Int32] = [], current = pid
        while let parent = parents[current], parent > 1, seen.insert(parent).inserted, result.count < 64 {
            result.append(parent); current = parent
        }
        return result
    }

    /// Environment is only a fallback for the viewer itself, never the panel's environment.
    public static func environmentFallback(_ environment: [String: String]) -> TerminalApplication? {
        guard environment["SSH_CONNECTION"] == nil, environment["SSH_TTY"] == nil, environment["TMUX"] == nil else { return nil }
        switch environment["TERM_PROGRAM"]?.lowercased() {
        case "apple_terminal": return TerminalApplication(bundleIdentifier: "com.apple.Terminal", name: "Terminal")
        case "ghostty": return TerminalApplication(bundleIdentifier: "com.mitchellh.ghostty", name: "Ghostty")
        case "iterm.app": return TerminalApplication(bundleIdentifier: "com.googlecode.iterm2", name: "iTerm2")
        case "wezterm": return TerminalApplication(bundleIdentifier: "com.github.wez.wezterm", name: "WezTerm")
        case "vscode": return TerminalApplication(bundleIdentifier: "com.microsoft.VSCode", name: "Visual Studio Code")
        default: return nil
        }
    }

    /// Match an exact process when known; never activate an arbitrary terminal instance.
    public static func activationCandidate(for association: TerminalApplication?, running: [TerminalApplication]) -> TerminalApplication? {
        guard let association, association.isValid else { return nil }
        let matches = running.filter { $0.isValid && $0.bundleIdentifier == association.bundleIdentifier }
        if let pid = association.pid { return matches.first { $0.pid == pid } }
        return matches.count == 1 ? matches[0] : nil
    }
}
