import Foundation
import AmuxProtocol

public struct ProcessSnapshot: Equatable, Sendable {
    public var pid: Int32
    public var pgid: Int32
    public var tpgid: Int32
    public var tty: String
    public var elapsed: TimeInterval
    public var state: String
    public var command: String
    public init(pid: Int32, pgid: Int32, tpgid: Int32, tty: String, elapsed: TimeInterval, state: String, command: String) {
        self.pid = pid; self.pgid = pgid; self.tpgid = tpgid; self.tty = tty; self.elapsed = elapsed; self.state = state; self.command = command
    }

    public var isForeground: Bool { pgid == tpgid && !state.contains("Z") }
    var executable: String {
        command.split(whereSeparator: \.isWhitespace).first.map { URL(fileURLWithPath: String($0)).lastPathComponent } ?? ""
    }
    public var isShell: Bool {
        ["zsh", "bash", "sh", "fish", "dash"].contains(executable.trimmingCharacters(in: CharacterSet(charactersIn: "-")))
    }
}

public enum ProcessTable {
    public static func capture() -> [ProcessSnapshot] {
        guard let data = try? Subprocess.capture("/bin/ps", ["-axo", "pid=,pgid=,tpgid=,tty=,etime=,stat=,command=", "-ww"]) else { return [] }
        return parse(String(decoding: data, as: UTF8.self))
    }

    public static func parse(_ text: String) -> [ProcessSnapshot] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            // Six padded columns, then the command with its own spacing intact.
            var fields: [Substring] = []
            var rest = line[...]
            while fields.count < 6 {
                rest = rest.drop { $0 == " " || $0 == "\t" }
                let end = rest.firstIndex { $0 == " " || $0 == "\t" } ?? rest.endIndex
                guard end > rest.startIndex else { break }
                fields.append(rest[..<end]); rest = rest[end...]
            }
            fields.append(rest.drop { $0 == " " || $0 == "\t" })
            guard fields.count == 7, !fields[6].isEmpty, let pid = Int32(fields[0]), let pgid = Int32(fields[1]), let tpgid = Int32(fields[2]),
                  let elapsed = elapsed(String(fields[4])) else { return nil }
            return ProcessSnapshot(pid: pid, pgid: pgid, tpgid: tpgid, tty: String(fields[3]), elapsed: elapsed,
                                   state: String(fields[5]), command: fields[6].trimmingCharacters(in: .whitespaces))
        }
    }

    /// ps etime is [[dd-]hh:]mm:ss on macOS.
    public static func elapsed(_ value: String) -> TimeInterval? {
        var text = Substring(value)
        var days: Double = 0
        if let dash = text.firstIndex(of: "-") {
            guard let parsed = Double(text[..<dash]) else { return nil }
            days = parsed; text = text[text.index(after: dash)...]
        }
        let parts = text.split(separator: ":").map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        let values = parts.compactMap { $0 }
        let hours = values.count == 3 ? values[0] : 0
        return days * 86400 + hours * 3600 + values[values.count - 2] * 60 + values[values.count - 1]
    }
}
