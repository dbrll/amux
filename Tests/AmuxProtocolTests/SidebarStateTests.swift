import Foundation
import Testing
@testable import AmuxProtocol

struct SidebarStateTests {
    @Test func olderStateLoadsWithoutLosingTitles() throws {
        let json = #"{"projectPaths":["/z","/a"],"sessionTitles":{"s":"MLP traing"}}"#
        let state = try JSONDecoder().decode(SidebarState.self, from: Data(json.utf8))
        #expect(state.projectPaths == ["/z", "/a"])
        #expect(state.sessionTitles["s"] == "MLP traing")
        #expect(state.sessionOrder == [:])
        #expect(state.closedProjectPaths == [])
    }

    @Test func projectsMoveBothDirectionsUsingInsertionSlots() {
        var state = SidebarState(projectPaths: ["a", "b", "c"])
        let moved1 = state.moveProject("a", to: 3)
        #expect(moved1)
        #expect(state.projectPaths == ["b", "c", "a"])
        let moved2 = state.moveProject("a", to: 0)
        #expect(moved2)
        #expect(state.projectPaths == ["a", "b", "c"])
        let sameSlot = state.moveProject("b", to: 2) // Same visual slot, not one row too far.
        #expect(sameSlot)
        #expect(state.projectPaths == ["a", "b", "c"])
    }

    @Test func sessionReorderAndCrossProjectRefusal() {
        var state = SidebarState(sessionOrder: ["p": ["one", "two", "three"]])
        let moved3 = state.moveSession("one", from: "p", to: "p", insertionIndex: 3, visibleIDs: ["one", "two", "three"])
        #expect(moved3)
        #expect(state.orderedSessions(in: "p", available: ["one", "two", "three"]) == ["two", "three", "one"])
        let previous = state
        let moved4 = state.moveSession("one", from: "p", to: "other", insertionIndex: 0, visibleIDs: ["two", "three", "one"])
        #expect(!moved4)
        #expect(state == previous)
    }

    @Test func refreshAppendsNewItemsWithoutUndoingUserOrder() {
        var state = SidebarState(projectPaths: ["z", "b"], sessionOrder: ["z": ["s3", "s1"]])
        state.reconcile(projects: ["a", "b", "z"], sessions: ["z": ["s1", "s2", "s3"]])
        #expect(state.projectPaths == ["z", "b", "a"])
        #expect(state.orderedSessions(in: "z", available: ["s1", "s2", "s3"]) == ["s3", "s1", "s2"])
    }

    @Test func temporarilyMissingSessionsRetainTheirSlots() {
        var state = SidebarState(sessionOrder: ["p": ["one", "missing", "two", "three"]])
        let moved5 = state.moveSession("three", from: "p", to: "p", insertionIndex: 0, visibleIDs: ["one", "two", "three"])
        #expect(moved5)
        #expect(state.sessionOrder["p"] == ["three", "missing", "one", "two"])
        state.reconcile(projects: ["p"], sessions: ["p": []])
        #expect(state.orderedSessions(in: "p", available: []) == [])
        #expect(state.orderedSessions(in: "p", available: ["one", "two", "three", "missing"]) == ["three", "missing", "one", "two"])
    }

    @Test func invalidMovesDoNotChangeState() {
        var state = SidebarState(projectPaths: ["a", "b"], sessionOrder: ["p": ["one", "two"]])
        let previous = state
        let moved6 = state.moveProject("missing", to: 0)
        #expect(!moved6)
        let moved7 = state.moveProject("a", to: -1)
        #expect(!moved7)
        let moved8 = state.moveProject("a", to: 3)
        #expect(!moved8)
        let moved9 = state.moveSession("one", from: "p", to: "p", insertionIndex: 3, visibleIDs: ["one", "two"])
        #expect(!moved9)
        let moved10 = state.moveSession("one", from: "p", to: "p", insertionIndex: 0, visibleIDs: ["one", "one"])
        #expect(!moved10)
        #expect(state == previous)
    }

    @Test func orderSurvivesJSONRoundTripAndRefresh() throws {
        var state = SidebarState(projectPaths: ["b", "a"], sessionTitles: ["one": "Nom exact é"], sessionOrder: ["b": ["two", "one"]])
        state.moveProject("a", to: 0)
        let data = try JSONEncoder().encode(state)
        var restored = try JSONDecoder().decode(SidebarState.self, from: data)
        restored.reconcile(projects: ["b", "a"], sessions: ["b": ["one", "two"]])
        #expect(restored == state)
    }

    @Test func defaultSessionTitlesAreNumberedWithinProject() {
        var state = SidebarState(sessionOrder: ["p": ["amux-c", "amux-a", "amux-b"]])
        state.assignDefaultSessionTitles(in: "p", available: ["amux-a", "amux-b", "amux-c"])
        #expect(state.sessionTitles["amux-c"] == "New Session")
        #expect(state.sessionTitles["amux-a"] == "New Session 2")
        #expect(state.sessionTitles["amux-b"] == "New Session 3")
        state.assignDefaultSessionTitles(in: "other", available: ["amux-d"])
        #expect(state.sessionTitles["amux-d"] == "New Session")
    }

    @Test func defaultTitlesPreserveUserNamesAndAvoidCollisions() {
        var state = SidebarState(sessionTitles: ["amux-a": "My work", "amux-b": "New Session", "amux-c": "New Session 3", "amux-explicit": "amux-explicit"])
        state.assignDefaultSessionTitles(in: "p", available: ["amux-a", "amux-b", "amux-c", "amux-explicit", "amux-new"])
        #expect(state.sessionTitles["amux-new"] == "New Session 2")
        #expect(state.sessionTitles["amux-a"] == "My work")
        #expect(state.sessionTitles["amux-explicit"] == "amux-explicit")
        #expect(state.sessionTitles["amux-c"] == "New Session 3")
    }

    @Test func defaultTitlesPersistAcrossRefreshAndRestart() throws {
        var state = SidebarState()
        state.assignDefaultSessionTitles(in: "p", available: ["amux-a", "amux-b"])
        let saved = state
        state = try JSONDecoder().decode(SidebarState.self, from: JSONEncoder().encode(state))
        state.assignDefaultSessionTitles(in: "p", available: ["amux-b", "amux-a"])
        #expect(state == saved)
        state.assignDefaultSessionTitles(in: "p", available: ["amux-a", "amux-b", "amux-c"])
        #expect(state.sessionTitles["amux-c"] == "New Session 3")
    }

    @Test func defaultTitlesLeaveForeignSessionsAndOtherProjectsAlone() {
        var state = SidebarState(sessionTitles: ["elsewhere": "New Session"])
        state.assignDefaultSessionTitles(in: "p", available: ["amux-a", "foreign"])
        #expect(state.sessionTitles["amux-a"] == "New Session")
        #expect(state.sessionTitles["foreign"] == nil)
        #expect(state.sessionTitles["elsewhere"] == "New Session")
    }

    @Test func closedLiveProjectStaysClosedAfterRefresh() throws {
        var state = SidebarState(projectPaths: ["p", "other"], sessionTitles: ["one": "Exact user title"], sessionOrder: ["p": ["two", "one"]])
        state.closeProject("p")
        state.closeProject("p")
        #expect(state.closedProjectPaths == ["p"])
        state = try JSONDecoder().decode(SidebarState.self, from: JSONEncoder().encode(state))
        state.reconcile(projects: ["p", "other", "new"], sessions: ["p": ["one", "two"], "other": ["three"]])
        #expect(state.projectPaths == ["other", "new"])
        #expect(state.sessionTitles["one"] == "Exact user title")
        #expect(state.sessionOrder["p"] == ["two", "one"])
    }

    @Test func reopenProjectKeepsSessionNamesAndOrder() {
        var state = SidebarState(projectPaths: ["p", "other"], sessionTitles: ["one": "Original name"], sessionOrder: ["p": ["two", "one"]])
        state.closeProject("p")
        state.openProject("p")
        state.openProject("p")
        state.reconcile(projects: ["p", "other"], sessions: ["p": ["one", "two"]])
        #expect(state.projectPaths == ["other", "p"])
        #expect(state.closedProjectPaths == [])
        #expect(state.orderedSessions(in: "p", available: ["one", "two"]) == ["two", "one"])
        #expect(state.sessionTitles["one"] == "Original name")
    }

    @Test func closedEmptyProjectDoesNotReappear() {
        var state = SidebarState(projectPaths: ["empty", "keep"])
        state.closeProject("empty")
        state.reconcile(projects: ["empty", "keep"], sessions: [:])
        #expect(state.projectPaths == ["keep"])
        state.openProject("empty")
        #expect(state.projectPaths == ["keep", "empty"])
    }

    @Test func forgettingAClosedSessionDropsItsTitleAndSlot() {
        var state = SidebarState(sessionTitles: ["one": "Kept", "two": "Gone"], sessionOrder: ["p": ["one", "two"], "q": ["three"]])
        state.forgetSession("two")
        #expect(state.sessionTitles == ["one": "Kept"])
        #expect(state.sessionOrder == ["p": ["one"], "q": ["three"]])
    }

    @Test func reconcileDeduplicatesWithoutSortingExistingItems() {
        var state = SidebarState(projectPaths: ["b", "b", "a"], sessionOrder: ["b": ["two", "two", "one"]])
        state.reconcile(projects: ["a", "b", "c", "c"], sessions: ["b": ["one", "three", "three"]])
        #expect(state.projectPaths == ["b", "a", "c"])
        #expect(state.sessionOrder["b"] == ["two", "one", "three"])
    }
}

struct ProjectTitleTests {
    @Test func aProjectShowsItsNameOrItsFolder() {
        var state = SidebarState()
        #expect(state.projectTitle("/Users/me/Developer/nanogpt") == "nanogpt")
        state.renameProject("/Users/me/Developer/nanogpt", to: "  GPT training ")
        #expect(state.projectTitle("/Users/me/Developer/nanogpt") == "GPT training")
        state.renameProject("/Users/me/Developer/nanogpt", to: "nanogpt")
        #expect(state.projectTitles.isEmpty, "the folder name is the default, not a name")
        state.renameProject("/Users/me/Developer/nanogpt", to: "x"); state.renameProject("/Users/me/Developer/nanogpt", to: "")
        #expect(state.projectTitles.isEmpty)
        let decoded = try? JSONDecoder().decode(SidebarState.self, from: Data(#"{"projectPaths":["/a"]}"#.utf8))
        #expect(decoded?.projectTitles == [:], "older sidebar.json files still load")
    }
}
