import Foundation
import Testing
import AmuxProtocol
@testable import AmuxSidebar

struct SidebarSessionPolicyTests {
    @Test func routesSessionsToAConnectedTerminal() {
        let first = ViewerConnection(name: "a", session: "one", active: true)
        let second = ViewerConnection(name: "b", session: "two", active: true)
        let stale = ViewerConnection(name: "stale", session: "three", active: false)
        let connections = [second, stale, first]
        #expect(SidebarSessionPolicy.terminal(for: "two", preferred: "a", connections: connections) == "b", "Use the terminal already displaying the session")
        #expect(SidebarSessionPolicy.terminal(for: "new", preferred: "b", connections: connections) == "b", "Reuse the last chosen terminal for a new session")
        #expect(SidebarSessionPolicy.terminal(for: "new", preferred: "gone", connections: connections) == "a", "Fall back deterministically to an active terminal")
        #expect(SidebarSessionPolicy.terminal(for: "three", preferred: "stale", connections: connections) == "a")
        #expect(SidebarSessionPolicy.terminal(for: "new", preferred: "main", connections: []) == nil, "Do not queue sessions to a phantom terminal")
        #expect(SidebarSessionPolicy.terminal(for: "three", preferred: nil, connections: [stale]) == nil)
        let duplicate = ViewerConnection(name: "c", session: "two", active: true)
        #expect(SidebarSessionPolicy.terminal(for: "two", preferred: "c", connections: [first, second, duplicate]) == "c")
    }

    @Test func onboardingOnlyForAConfirmedEmptyList() {
        #expect(SidebarSessionPolicy.needsProjectAtLaunch(sessionCount: 0))
        #expect(!SidebarSessionPolicy.needsProjectAtLaunch(sessionCount: nil), "A failed list request must not be treated as an empty installation")
        #expect(!SidebarSessionPolicy.needsProjectAtLaunch(sessionCount: 6), "Existing sessions, including hidden projects, must suppress onboarding")
    }
}
