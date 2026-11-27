import AppKit
import AmuxProtocol

private struct LiveViewer: Decodable {
    var name: String
    var pid: Int32?
    var terminal: TerminalApplication?
}

@main @MainActor
private struct TerminalIntegrationProbe {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            func option(_ name: String) -> String? {
                guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
                return args[index + 1]
            }
            let reported: TerminalApplication?
            let detected: TerminalApplication?
            let viewerPID: Int32?
            if let name = option("--viewer") {
                let reply = try HostRPC.call(RPCRequest(action: .viewerList))
                let viewers = try JSONDecoder().decode([LiveViewer].self, from: Data(reply.output.utf8))
                guard let viewer = viewers.first(where: { $0.name == name }), let pid = viewer.pid else { throw failure("Test viewer not registered") }
                reported = viewer.terminal; viewerPID = pid
                detected = TerminalIntegration.detect(viewerPID: pid, environment: [:])
            } else {
                viewerPID = nil; detected = TerminalIntegration.detect(); reported = detected
            }
            if let expected = option("--expect") {
                guard detected?.bundleIdentifier == expected, reported?.bundleIdentifier == expected else {
                    throw failure("Wrong terminal: detected=\(detected?.bundleIdentifier ?? "unknown"), reported=\(reported?.bundleIdentifier ?? "unknown"), expected=\(expected)")
                }
            }
            var activated = false
            if args.contains("--activate") {
                guard TerminalIntegration.activate(reported, viewerPID: viewerPID) else { throw failure("Application activation failed") }
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline && NSWorkspace.shared.frontmostApplication?.processIdentifier != detected?.pid {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == detected?.pid else { throw failure("Wrong application in front") }
                activated = true
            }
            var result: [String: Any] = ["activated": activated]
            if let detected { result["detected"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(detected)) }
            if let reported { result["reported"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reported)) }
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        } catch {
            fputs("Terminal integration test failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    private static func failure(_ text: String) -> NSError {
        NSError(domain: "AMUXTerminalTest", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
