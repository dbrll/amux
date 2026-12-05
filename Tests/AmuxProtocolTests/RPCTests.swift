import Foundation
import Testing
@testable import AmuxProtocol

struct RPCTests {
    @Test func actionsKeepTheirWireNames() throws {
        let request = RPCRequest(action: .viewerSelect, viewer: "tab", session: "amux-x", project: "/p")
        let json = try #require(String(data: JSONEncoder().encode(request), encoding: .utf8))
        #expect(json.contains(#""action":"viewer-select""#))
        #expect(RPCAction.allCases.map(\.rawValue).sorted() ==
                ["create", "identity", "kill", "list", "sidebar-load", "sidebar-save", "viewer-close", "viewer-list", "viewer-poll", "viewer-register", "viewer-select", "viewer-unregister"])
    }

    @Test func unknownActionIsRejected() {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RPCRequest.self, from: Data(#"{"action":"import"}"#.utf8)) }
    }

    @Test func replyCarriesErrorCodeAndToleratesUnknownOnes() throws {
        let reply = RPCReply(ok: false, output: "", error: "replaced", code: .viewerReplaced)
        #expect(try JSONDecoder().decode(RPCReply.self, from: JSONEncoder().encode(reply)).code == .viewerReplaced)
        let newer = try JSONDecoder().decode(RPCReply.self, from: Data(#"{"ok":false,"output":"","error":"x","code":"future"}"#.utf8))
        #expect(newer.code == nil && newer.error == "x")
        let older = try JSONDecoder().decode(RPCReply.self, from: Data(#"{"ok":true,"output":"y"}"#.utf8))
        #expect(older.code == nil && older.output == "y")
    }

    @Test func sessionsAnotherZmxStartedAreUnreachable() {
        let text = "  name=amux-a\terr=Unexpected\tstatus=unreachable\n  name=amux-b\tpid=12\tclients=0\tcwd=/tmp\n"
        #expect(ZmxList.parse(text).map(\.unreachable) == [true, false])
        let processes = """
        /Users/me/Library/Application Support/AMUX/bin/zmx run amux-291e -d /bin/zsh -l
        /Users/me/.local/libexec/amux/zmx run amux-8098 -d exec /bin/zsh -l
        /opt/homebrew/bin/zmx attach amux-9fdd
        /opt/homebrew/bin/zmx list
        vim /tmp/zmx run amux-x
        """
        #expect(ZmxList.sessionStarters(processes: processes) == [
            "/Users/me/Library/Application Support/AMUX/bin/zmx", "/Users/me/.local/libexec/amux/zmx", "/opt/homebrew/bin/zmx"])
    }

    @Test func names() {
        #expect(Naming.isSessionName(Naming.newSessionName()))
        #expect(!Naming.isSessionName("amux-"))
        #expect(!Naming.isSessionName("other-1"))
        #expect(!Naming.isSessionName("amux-a b"))
        #expect(Naming.isViewerName("tab-ttys003"))
        #expect(!Naming.isViewerName("../x"))
    }

    @Test func socketAddressRejectsOverlongPaths() {
        #expect(HostRPC.socketAddress("/tmp/a.sock") != nil)
        #expect(HostRPC.socketAddress("/" + String(repeating: "x", count: 200)) == nil)
    }
}

struct ZmxListTests {
    @Test func parsesTabSeparatedRowsWithFileURLs() {
        let text = "  name=amux-a\tpid=70450\tclients=0\tcreated=1795263427\tcwd=file://laptop.local/Users/me/My%20Project\n" +
            "→ name=amux-b\tpid=12\tcwd=/plain/path\n" +
            "garbage line\n" +
            "  name=other\tpid=x\n"
        #expect(ZmxList.parse(text) == [
            ZmxSession(name: "amux-a", pid: 70450, cwd: "/Users/me/My Project"),
            ZmxSession(name: "amux-b", pid: 12, cwd: "/plain/path"),
            ZmxSession(name: "other", pid: nil, cwd: ""),
        ])
    }

    @Test func filterKeepsOriginalLines() {
        let text = "  name=amux-a\tpid=1\n  name=other\tpid=2\n"
        #expect(ZmxList.filter(text) { $0.hasPrefix("amux-") } == "  name=amux-a\tpid=1\n")
        #expect(ZmxList.filter(text) { _ in false } == "")
    }
}
