import Foundation
import Darwin

/// What a new session inherits from the user's account rather than from launchd,
/// whose environment has neither the login shell nor a locale.
public struct SessionEnvironment: Equatable, Sendable {
    public var shell: String
    public var lang: String
    public init(shell: String, lang: String) { self.shell = shell; self.lang = lang }

    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> SessionEnvironment {
        SessionEnvironment(shell: loginShell(), lang: lang(environment: environment, localeIdentifier: Locale.current.identifier))
    }

    /// The account's shell (as set by chsh), not `$SHELL` from the launching process.
    public static func loginShell(isExecutable: (String) -> Bool = { access($0, X_OK) == 0 }) -> String {
        let recorded = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        return validShell(recorded, isExecutable: isExecutable)
    }

    static func validShell(_ path: String?, isExecutable: (String) -> Bool) -> String {
        guard let path, path.hasPrefix("/"), isExecutable(path) else { return "/bin/zsh" }
        return path
    }

    /// Keep an explicit LANG; otherwise derive it from the user's macOS locale, like Terminal.app.
    public static func lang(environment: [String: String], localeIdentifier: String,
                            isInstalled: (String) -> Bool = { FileManager.default.fileExists(atPath: "/usr/share/locale/\($0)") }) -> String {
        if let explicit = environment["LANG"], !explicit.isEmpty { return explicit }
        // "fr_FR@rg=bezzzz" or "fr-FR" → "fr_FR"
        let base = localeIdentifier.split(separator: "@").first.map(String.init)?.replacingOccurrences(of: "-", with: "_") ?? ""
        let candidate = base + ".UTF-8"
        return !base.isEmpty && isInstalled(candidate) ? candidate : "en_US.UTF-8"
    }
}
