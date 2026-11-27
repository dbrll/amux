import Foundation
import Darwin

/// Shared, independently testable restoration rules. Never interpret `ps command` as shell input.
public enum Restoration {
    public static func shellCommand(arguments: [String]) -> String? {
        guard !arguments.isEmpty, arguments.allSatisfy({ argument in
            !argument.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else { return nil }
        return arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    /// POSIX sh script printing a transcript completely before the shell can emit a prompt.
    public static func replayBootstrap(path: String, readyPath: String? = nil, shell: [String]) -> String? {
        guard let replay = shellCommand(arguments: ["/bin/cat", path]),
              let command = shellCommand(arguments: shell) else { return nil }
        var marker = ""
        if let readyPath {
            guard let touch = shellCommand(arguments: ["/usr/bin/touch", readyPath]) else { return nil }
            marker = "umask 077; \(touch) || exit; "
        }
        return "\(replay) || exit; \(marker)exec \(command)"
    }

    /// KERN_PROCARGS2 preserves argument boundaries, unlike `ps -o command`.
    public static func arguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0) }
        guard result == 0 else { return nil }
        return decodeArguments(Data(data.prefix(size)))
    }

    public static func decodeArguments(_ data: Data) -> [String]? {
        let bytes = Array(data)
        guard bytes.count >= 4 else { return nil }
        let argc = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 100_000 else { return nil }
        var index = 4
        // Kernel executable path, followed by NUL padding, then argv[0].
        while index < bytes.count && bytes[index] != 0 { index += 1 }
        while index < bytes.count && bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        for _ in 0..<argc {
            let start = index
            while index < bytes.count && bytes[index] != 0 { index += 1 }
            guard index < bytes.count, let argument = String(bytes: bytes[start..<index], encoding: .utf8) else { return nil }
            arguments.append(argument); index += 1
        }
        return arguments
    }

    public static func agentMatches(recordPID: Int32?, recordedAt: Double?, pid: Int32, processStart: Double) -> Bool {
        guard recordPID == pid, let recordedAt else { return false }
        // ps etime is rounded to seconds. PID + timestamp rejects records from previous processes.
        return recordedAt >= processStart - 1 && recordedAt <= Date().timeIntervalSince1970 + 1
    }

    /// History is a transcript, not a terminal snapshot. Discard cursor/mode sequences
    /// before writing it to a fresh shell.
    public static func transcript(_ text: String) -> String {
        enum State { case text, escape, escapeIntermediate, csi, string, stringEscape }
        var state = State.text
        var output = ""
        for scalar in text.unicodeScalars {
            switch state {
            case .text:
                if scalar.value == 0x1b { state = .escape }
                else if scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) { output.unicodeScalars.append(scalar) }
            case .escape:
                if scalar == "[" { state = .csi }
                else if scalar == "]" || scalar == "P" || scalar == "_" || scalar == "^" || scalar == "X" { state = .string }
                else if (0x20...0x2f).contains(scalar.value) { state = .escapeIntermediate }
                else { state = .text }
            case .escapeIntermediate:
                if (0x30...0x7e).contains(scalar.value) { state = .text }
            case .csi:
                if (0x40...0x7e).contains(scalar.value) { state = .text }
            case .string:
                if scalar.value == 7 { state = .text }
                else if scalar.value == 0x1b { state = .stringEscape }
            case .stringEscape:
                state = scalar == "\\" ? .text : .string
            }
        }
        return output.replacingOccurrences(of: "\n", with: "\r\n")
    }
}
