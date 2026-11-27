import AppKit

@MainActor
private final class ContextTree: NSObject, NSOutlineViewDataSource {
    let items = [NSObject(), NSObject()]
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? 2 : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { items[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
}

@MainActor
private final class ContextTarget: NSObject {
    var outline: SessionOutlineView!
    var actions: [String] = []
    @objc func openInNewTab(_ sender: Any?) { actions.append("open:\(outline.contextRow)") }
    @objc func renameProject(_ sender: Any?) { actions.append("rename-project:\(outline.contextRow)") }
    @objc func rename(_ sender: Any?) { actions.append("rename:\(outline.contextRow)") }
    @objc func closeSession(_ sender: Any?) { actions.append("session:\(outline.contextRow)") }
    @objc func closeProject(_ sender: Any?) { actions.append("project:\(outline.contextRow)") }
    @objc func newSession(_ sender: Any?) { actions.append("new-session:\(outline.contextRow)") }
    @objc func newProject(_ sender: Any?) { actions.append("new-project") }
}

@main @MainActor
private struct SidebarContextMenuTests {
    static func main() {
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let outline = SessionOutlineView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        outline.headerView = nil; outline.rowHeight = 27
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree")))
        let tree = ContextTree(); outline.dataSource = tree
        let target = ContextTarget(); target.outline = outline
        let menus = makeSidebarContextMenus(target: target, openInNewTab: #selector(ContextTarget.openInNewTab(_:)), renameSession: #selector(ContextTarget.rename(_:)), renameProject: #selector(ContextTarget.renameProject(_:)), closeSession: #selector(ContextTarget.closeSession(_:)), closeProject: #selector(ContextTarget.closeProject(_:)), newSession: #selector(ContextTarget.newSession(_:)), newProject: #selector(ContextTarget.newProject(_:)))
        outline.contextMenuForRow = { row in row < 0 ? menus.empty : (row == 0 ? menus.project : menus.session) }
        window.contentView!.addSubview(outline)
        window.makeKeyAndOrderFront(nil); outline.reloadData()
        func menu(at point: NSPoint) -> NSMenu? {
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: outline.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            return outline.menu(for: event)
        }
        func point(_ row: Int) -> NSPoint {
            let rect = outline.rect(ofRow: row)
            return NSPoint(x: 30, y: rect.midY)
        }
        outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let project = menu(at: point(0))!
        precondition(project === menus.project)
        precondition(project.items.map(\.title) == ["New Session", "Rename Project", "Close Project"], "Project menu must contain no session rename/close actions")
        project.performActionForItem(at: 0); project.performActionForItem(at: 1); project.performActionForItem(at: 2)
        precondition(target.actions == ["new-session:0", "rename-project:0", "project:0"], "Act on the right-clicked project, not the selected session's project")
        precondition(outline.selectedRow == 1)
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let session = menu(at: point(1))!
        precondition(session === menus.session && session !== project)
        precondition(session.items.map(\.title) == ["Open in New Terminal Tab", "", "Rename Session", "Close Session"])
        session.performActionForItem(at: 0); session.performActionForItem(at: 2); session.performActionForItem(at: 3)
        precondition(target.actions == ["new-session:0", "rename-project:0", "project:0", "open:1", "rename:1", "session:1"])
        precondition(outline.selectedRow == 0)
        let empty = menu(at: NSPoint(x: 30, y: 150))!
        precondition(empty === menus.empty && empty.items.map(\.title) == ["New Project"])
        precondition(outline.contextRow == -1, "Blank space must clear the context target")
        empty.performActionForItem(at: 0)
        precondition(target.actions.last == "new-project")
        let scroll = SidebarScrollView()
        scroll.emptyContextMenu = { menus.empty }
        let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        precondition(scroll.menu(for: event) === menus.empty, "Blank scroll-view area must also offer New Project")
        window.close()
        print("PASS: project New Session, session actions, blank-area New Project, scroll-view fallback, right-click target independent of selection (no sessions touched)")
    }
}
