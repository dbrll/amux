import Foundation
import Testing
@testable import AmuxProtocol

struct TerminalAssociationTests {
    private let terminal = TerminalApplication(bundleIdentifier: "com.apple.Terminal", pid: 100, name: "Terminal")
    private let ghostty = TerminalApplication(bundleIdentifier: "com.mitchellh.ghostty", pid: 200, name: "Ghostty")

    @Test func knownEnvironmentFallbacks() {
        #expect(TerminalApplication.environmentFallback(["TERM_PROGRAM": "Apple_Terminal"])?.bundleIdentifier == terminal.bundleIdentifier)
        #expect(TerminalApplication.environmentFallback(["TERM_PROGRAM": "ghostty"])?.bundleIdentifier == ghostty.bundleIdentifier)
        #expect(TerminalApplication.environmentFallback(["TERM_PROGRAM": "iTerm.app"])?.bundleIdentifier == "com.googlecode.iterm2")
        #expect(TerminalApplication.environmentFallback([:]) == nil)
        #expect(TerminalApplication.environmentFallback(["TERM_PROGRAM": "unknown", "__CFBundleIdentifier": terminal.bundleIdentifier]) == nil)
    }
    @Test func remoteAndMultiplexerEnvironmentIsNotTrusted() {
        for key in ["SSH_CONNECTION", "SSH_TTY", "TMUX"] {
            #expect(TerminalApplication.environmentFallback(["TERM_PROGRAM": "Apple_Terminal", key: "present"]) == nil)
        }
    }
    @Test func ancestorTraversalIsBoundedAndDoesNotGuess() {
        #expect(TerminalApplication.ancestorPIDs(of: 30, parents: [30: 20, 20: 10, 10: 1]) == [20, 10])
        #expect(TerminalApplication.ancestorPIDs(of: 30, parents: [30: 20, 20: 30]) == [20])
        #expect(TerminalApplication.ancestorPIDs(of: 30, parents: [:]) == [])
    }
    @Test func correctTerminalInsteadOfFirstRunningApplication() {
        #expect(TerminalApplication.activationCandidate(for: terminal, running: [ghostty, terminal]) == terminal)
        #expect(TerminalApplication.activationCandidate(for: ghostty, running: [terminal, ghostty]) == ghostty)
        #expect(TerminalApplication.activationCandidate(for: nil, running: [ghostty]) == nil)
    }
    @Test func exactInstanceAndStalePIDProtection() {
        let other = TerminalApplication(bundleIdentifier: terminal.bundleIdentifier, pid: 101, name: "Terminal")
        #expect(TerminalApplication.activationCandidate(for: terminal, running: [other, terminal]) == terminal)
        #expect(TerminalApplication.activationCandidate(for: terminal, running: [other]) == nil)
        let reusedPID = TerminalApplication(bundleIdentifier: ghostty.bundleIdentifier, pid: 100, name: "Ghostty")
        #expect(TerminalApplication.activationCandidate(for: terminal, running: [reusedPID]) == nil)
    }
    @Test func bundleOnlyFallbackRequiresUniqueInstance() {
        let fallback = TerminalApplication(bundleIdentifier: terminal.bundleIdentifier, name: "Terminal")
        #expect(TerminalApplication.activationCandidate(for: fallback, running: [ghostty, terminal]) == terminal)
        let other = TerminalApplication(bundleIdentifier: terminal.bundleIdentifier, pid: 101, name: "Terminal")
        #expect(TerminalApplication.activationCandidate(for: fallback, running: [terminal, other]) == nil)
    }
    @Test func invalidAssociationsAreRejected() {
        #expect(!TerminalApplication(bundleIdentifier: "bad\nidentifier", pid: 100, name: "Terminal").isValid)
        #expect(!TerminalApplication(bundleIdentifier: terminal.bundleIdentifier, pid: -1, name: "Terminal").isValid)
        #expect(!TerminalApplication(bundleIdentifier: terminal.bundleIdentifier, name: "bad\rname").isValid)
        #expect(terminal.isValid)
    }
    @Test func rpcMetadataAndOlderViewerStateDecoding() throws {
        let oldJSON = #"{"name":"main","session":null,"project":null,"generation":3}"#
        let old = try JSONDecoder().decode(ViewerState.self, from: Data(oldJSON.utf8))
        #expect(old.pid == nil); #expect(old.terminal == nil)
        let request = RPCRequest(action: .viewerRegister, viewer: "test", pid: 300, terminal: terminal)
        let restored = try JSONDecoder().decode(RPCRequest.self, from: JSONEncoder().encode(request))
        #expect(restored.terminal == terminal)
        #expect(restored.pid == 300)
    }
}
