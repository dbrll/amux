import Foundation
import Testing
@testable import AmuxProtocol
import Darwin

struct RestorationTests {
    @Test func subprocessDescriptorsDoNotAccumulateWithoutARunLoop() throws {
        func openDescriptors() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        _ = try Subprocess.capture("/usr/bin/true", []) // Warm up Foundation's process machinery.
        let before = openDescriptors()
        for _ in 0..<200 { _ = try Subprocess.capture("/usr/bin/true", []) }
        for _ in 0..<20 { _ = try? Subprocess.capture("/amux-test-executable-does-not-exist", []) }
        let after = openDescriptors()
        #expect(after <= before + 3)
    }

    @Test func argumentsKeepSpacesMetacharactersQuotesAndEmptyArguments() throws {
        let values = ["/usr/bin/printf", "%s\\n", "one argument; echo UNEXPECTED", "$(echo UNEXPECTED)", "a'b", "", "é"]
        let command = try #require(Restoration.shellCommand(arguments: values))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", command]
        let output = Pipe(); process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: data, as: UTF8.self) == values.dropFirst(2).joined(separator: "\n") + "\n")
    }

    @Test func controlCharactersAreNotPrefilled() {
        for value in ["line\nbreak", "carriage\rreturn", "\u{1b}[31m", "nul\0", "tab\t"] {
            #expect(Restoration.shellCommand(arguments: ["echo", value]) == nil)
        }
        #expect(Restoration.shellCommand(arguments: []) == nil)
    }

    @Test func kernelArgumentDecodingPreservesBoundaries() {
        var argc: Int32 = 4
        var data = withUnsafeBytes(of: &argc) { Data($0) }
        data.append(contentsOf: Array("/usr/bin/example\0\0\0example\0a b; c\0\0last\0ENV=value\0".utf8))
        #expect(Restoration.decodeArguments(data) == ["example", "a b; c", "", "last"])
    }

    @Test func invalidKernelArgumentsFailClosed() {
        #expect(Restoration.decodeArguments(Data()) == nil)
        var argc: Int32 = 5
        var data = withUnsafeBytes(of: &argc) { Data($0) }
        data.append(contentsOf: Array("/bin/x\0x\0".utf8))
        #expect(Restoration.decodeArguments(data) == nil)
    }

    @Test func readActualKernelArguments() throws {
        let args = try #require(Restoration.arguments(pid: getpid()))
        #expect(args == CommandLine.arguments)
        #expect(Restoration.arguments(pid: -1) == nil)
    }

    @Test func oldOrUnboundAgentRecordsNeverResume() {
        let now = Date().timeIntervalSince1970
        #expect(!Restoration.agentMatches(recordPID: nil, recordedAt: now, pid: 42, processStart: now - 10))
        #expect(!Restoration.agentMatches(recordPID: 41, recordedAt: now, pid: 42, processStart: now - 10))
        #expect(!Restoration.agentMatches(recordPID: 42, recordedAt: now - 100, pid: 42, processStart: now - 10))
        #expect(!Restoration.agentMatches(recordPID: 42, recordedAt: nil, pid: 42, processStart: now - 10))
        #expect(Restoration.agentMatches(recordPID: 42, recordedAt: now - 5, pid: 42, processStart: now - 10))
    }

    @Test func transcriptDropsCursorAndTerminalModes() {
        let vt = "\u{1b}[?2004hhello\u{1b}[31m world\u{1b}[0m\r\nsecond\u{1b}[10;42H\u{1b}[0m"
        #expect(Restoration.transcript(vt) == "hello world\r\nsecond")
    }

    @Test func transcriptRemovesOSCAndDCS() {
        let text = "A\u{1b}]2;title\u{7}B\u{1b}]52;c;clipboard\u{1b}\\C\u{1b}Psecret\u{1b}\\D"
        #expect(Restoration.transcript(text) == "ABCD")
    }

    @Test func largeHistoryCanBeStreamedWithoutArgumentLimit() throws {
        let text = String(repeating: "history line with enough text\n", count: 50_000)
        let replay = Data(Restoration.transcript(text).utf8)
        #expect(replay.count > 1_100_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try replay.write(to: url)
        let marker = url.appendingPathExtension("ready")
        defer { try? FileManager.default.removeItem(at: marker) }
        let bootstrap = try #require(Restoration.replayBootstrap(path: url.path, readyPath: marker.path, shell: ["/usr/bin/printf", "NEW_PROMPT_MARKER"]))
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", bootstrap]
        let pipe = Pipe(); process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(output == replay + Data("NEW_PROMPT_MARKER".utf8))
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }
}
