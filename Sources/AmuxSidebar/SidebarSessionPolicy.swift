import Foundation
import AmuxProtocol

enum SidebarSessionPolicy {
    static func terminal(for session: String, preferred: String?, connections: [ViewerConnection]) -> String? {
        let active = connections.filter(\.active).sorted { $0.name < $1.name }
        let showing = active.filter { $0.session == session }
        if let existing = showing.first(where: { $0.name == preferred }) ?? showing.first { return existing.name }
        return active.first(where: { $0.name == preferred })?.name ?? active.first?.name
    }

    static func needsProjectAtLaunch(sessionCount: Int?) -> Bool { sessionCount == 0 }
}
