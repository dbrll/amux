import Foundation

/// One row of `zmx list`: tab-separated `key=value` fields, `cwd` being a file:// URL.
public struct ZmxSession: Equatable, Sendable {
    public var name: String
    public var pid: Int32?
    public var cwd: String
    /// Listed, but its daemon does not answer this zmx: typically started by another zmx version.
    public var unreachable: Bool
    public init(name: String, pid: Int32? = nil, cwd: String = "", unreachable: Bool = false) {
        self.name = name; self.pid = pid; self.cwd = cwd; self.unreachable = unreachable
    }
}

/// The only parser of `zmx list` output; host, CLI and panel all go through it.
public enum ZmxList {
    public static func parse(_ text: String) -> [ZmxSession] {
        text.split(whereSeparator: \.isNewline).compactMap(parse(line:))
    }

    public static func parse<S: StringProtocol>(line: S) -> ZmxSession? {
        var fields: [String: String] = [:]
        for raw in line.split(separator: "\t") {
            // The first column may carry a marker before `name=`.
            var field = raw.trimmingCharacters(in: .whitespaces)
            if fields.isEmpty, let start = field.range(of: "name=") { field = String(field[start.lowerBound...]) }
            guard let equals = field.firstIndex(of: "=") else { continue }
            fields[String(field[..<equals])] = String(field[field.index(after: equals)...])
        }
        guard let name = fields["name"], !name.isEmpty else { return nil }
        return ZmxSession(name: name, pid: fields["pid"].flatMap { Int32($0) }, cwd: path(fromCwd: fields["cwd"] ?? ""),
                          unreachable: fields["status"] == "unreachable")
    }

    /// The text of the listed rows whose session name satisfies `include`, for human output.
    public static func filter(_ text: String, include: (String) -> Bool) -> String {
        let lines = text.split(whereSeparator: \.isNewline).filter { parse(line: $0).map { include($0.name) } ?? false }
        return lines.map(String.init).joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// The zmx executables running amux sessions, from `ps -axo args=`: `/path/to/zmx run amux-…`.
    public static func sessionStarters(processes: String) -> Set<String> {
        Set(processes.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard let match = line.range(of: "^/.+/zmx (?=(run|attach) amux-)", options: .regularExpression) else { return nil }
            return String(line[match].dropLast())
        })
    }

    static func path(fromCwd value: String) -> String {
        if value.hasPrefix("file:"), let url = URL(string: value), url.isFileURL { return url.path }
        return value
    }
}
