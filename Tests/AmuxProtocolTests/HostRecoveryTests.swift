import Foundation
import Testing
@testable import AmuxProtocol
import Darwin

struct HostRecoveryTests {
    @Test func onlyTransportFailuresAreTransient() {
        for code in [ENOENT, ECONNREFUSED, ECONNRESET, EPIPE, EPROTO, EAGAIN, ETIMEDOUT, EINTR] {
            #expect(HostConnection.isTransient(NSError(domain: "AMUX", code: Int(code))))
        }
        #expect(!HostConnection.isTransient(NSError(domain: "AMUX", code: 1)))
        #expect(!HostConnection.isTransient(NSError(domain: "AMUXProcess", code: Int(EPROTO))))
    }
    @Test func mutatingRequestsAreNeverRetried() {
        for action in RPCAction.allCases where ![.list, .identity, .viewerRegister, .viewerPoll, .viewerList, .sidebarLoad].contains(action) {
            #expect(!action.isIdempotent)
            #expect(throws: (any Error).self) { try HostConnection.callWhenReady(RPCRequest(action: action)) }
        }
    }
    @Test func invalidProcessesCannotOwnATerminal() {
        #expect(!ForegroundTerminal.isActive(pid: 0))
        #expect(!ForegroundTerminal.isActive(pid: -1))
        #expect(!ForegroundTerminal.isActive(pid: Int32.max))
        #expect(!ForegroundTerminal.isActive(pid: getpid(), observedAt: 0))
    }
}
