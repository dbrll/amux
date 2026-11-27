import Foundation

public enum Subprocess {
    /// The host uses poll(), not an AppKit run loop. Foundation's autoreleased
    /// Process/Pipe objects must be drained for EACH subprocess, not at app exit.
    public static func capture(_ executable: String, _ arguments: [String],
                               environment: [String: String]? = nil, cwd: String? = nil) throws -> Data {
        try autoreleasepool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let environment { process.environment = environment }
            if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe; process.standardError = pipe
            defer {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw NSError(domain: "AMUXProcess", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey:
                    detail.isEmpty ? "\(URL(fileURLWithPath: executable).lastPathComponent) exited \(process.terminationStatus)" : detail])
            }
            return output
        }
    }
}
