import Foundation

public struct SidebarState: Codable, Equatable {
    public var projectPaths: [String]
    public var sessionTitles: [String: String]
    public var sessionOrder: [String: [String]]
    public var closedProjectPaths: [String]
    /// Names given to projects; otherwise a project shows its folder name.
    public var projectTitles: [String: String] = [:]

    public init(projectPaths: [String] = [], sessionTitles: [String: String] = [:], sessionOrder: [String: [String]] = [:], closedProjectPaths: [String] = []) {
        self.projectPaths = projectPaths
        self.sessionTitles = sessionTitles
        self.sessionOrder = sessionOrder
        self.closedProjectPaths = closedProjectPaths
    }

    private enum CodingKeys: String, CodingKey { case projectPaths, sessionTitles, sessionOrder, closedProjectPaths, projectTitles }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        projectPaths = try values.decodeIfPresent([String].self, forKey: .projectPaths) ?? []
        sessionTitles = try values.decodeIfPresent([String: String].self, forKey: .sessionTitles) ?? [:]
        sessionOrder = try values.decodeIfPresent([String: [String]].self, forKey: .sessionOrder) ?? [:]
        closedProjectPaths = try values.decodeIfPresent([String].self, forKey: .closedProjectPaths) ?? []
        projectTitles = try values.decodeIfPresent([String: String].self, forKey: .projectTitles) ?? [:]
    }

    /// Append newly discovered items without sorting away a user's existing order.
    public mutating func reconcile(projects: [String], sessions: [String: [String]]) {
        let closed = Set(closedProjectPaths)
        projectPaths = Self.merge(projectPaths, projects).filter { !closed.contains($0) }
        for (project, ids) in sessions {
            // Keep temporarily absent IDs, so restored sessions recover their old position.
            sessionOrder[project] = Self.merge(sessionOrder[project] ?? [], ids)
        }
    }

    public mutating func closeProject(_ path: String) {
        projectPaths.removeAll { $0 == path }
        if !closedProjectPaths.contains(path) { closedProjectPaths.append(path) }
    }

    /// The folder name, or nothing, restores the default name.
    public mutating func renameProject(_ path: String, to title: String) {
        let folder = URL(fileURLWithPath: path).lastPathComponent
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        projectTitles[path] = trimmed.isEmpty || trimmed == folder ? nil : trimmed
    }

    public func projectTitle(_ path: String) -> String {
        projectTitles[path] ?? URL(fileURLWithPath: path).lastPathComponent
    }

    public mutating func openProject(_ path: String) {
        closedProjectPaths.removeAll { $0 == path }
        projectPaths = Self.merge(projectPaths, [path])
    }

    /// Name untitled owned sessions without changing their backend IDs or user titles.
    public mutating func assignDefaultSessionTitles(in project: String, available: [String]) {
        var used = Set(available.compactMap { sessionTitles[$0] })
        for id in orderedSessions(in: project, available: available) where id.hasPrefix(Naming.sessionPrefix) && sessionTitles[id] == nil {
            var number = 1
            var title = "New Session"
            while used.contains(title) {
                number += 1
                title = "New Session \(number)"
            }
            sessionTitles[id] = title
            used.insert(title)
        }
    }

    /// Forget a closed session's title and position. Not for sessions that are only temporarily missing.
    public mutating func forgetSession(_ id: String) {
        sessionTitles.removeValue(forKey: id)
        for (project, ids) in sessionOrder { sessionOrder[project] = ids.filter { $0 != id } }
    }

    public func orderedSessions(in project: String, available: [String]) -> [String] {
        let availableSet = Set(available)
        return Self.merge(sessionOrder[project] ?? [], available).filter { availableSet.contains($0) }
    }

    /// Indices use AppKit's insertion-slot convention (before removal of the dragged item).
    @discardableResult
    public mutating func moveProject(_ path: String, to insertionIndex: Int) -> Bool {
        guard let moved = Self.moving(path, in: projectPaths, to: insertionIndex) else { return false }
        projectPaths = moved
        return true
    }

    @discardableResult
    public mutating func moveSession(_ id: String, from source: String, to target: String,
                                     insertionIndex: Int, visibleIDs: [String]) -> Bool {
        guard source == target,
              let moved = Self.moving(id, in: visibleIDs, to: insertionIndex) else { return false }
        // Reorder only visible slots, retaining the positions of temporarily missing sessions.
        let full = Self.merge(sessionOrder[source] ?? [], visibleIDs)
        let visible = Set(visibleIDs)
        var next = moved.makeIterator()
        sessionOrder[source] = full.map { visible.contains($0) ? next.next()! : $0 }
        return true
    }

    private static func merge(_ saved: [String], _ discovered: [String]) -> [String] {
        var seen = Set<String>()
        let uniqueSaved = saved.filter { seen.insert($0).inserted }
        return uniqueSaved + discovered.sorted().filter { seen.insert($0).inserted }
    }

    private static func moving(_ id: String, in ids: [String], to index: Int) -> [String]? {
        guard Set(ids).count == ids.count, let old = ids.firstIndex(of: id), (0...ids.count).contains(index) else { return nil }
        var result = ids
        result.remove(at: old)
        result.insert(id, at: index > old ? index - 1 : index)
        return result
    }
}
