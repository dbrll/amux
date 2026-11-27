import AppKit

@MainActor
private final class ClickTree: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var items = [NSObject(), NSObject(), NSObject()]
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? items.count : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { items[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let cell = NSTableCellView()
        let field = InlineSessionNameField(labelWithString: item as? NSObject === items[0] ? "Project" : "Session")
        field.frame = NSRect(x: 4, y: 3, width: 130, height: 20)
        cell.addSubview(field); cell.textField = field
        return cell
    }
}

@main @MainActor
private struct SidebarClickTests {
    static func main() {
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let outline = SessionOutlineView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        outline.headerView = nil; outline.rowHeight = 27
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree")); column.width = 320; outline.addTableColumn(column)
        let tree = ClickTree(); outline.dataSource = tree; outline.delegate = tree
        window.contentView!.addSubview(outline)
        window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true); outline.reloadData(); window.layoutIfNeeded()
        var renames = 0
        var opens: [Int] = []
        outline.openClicked = { opens.append($0) }
        outline.renameSelected = {
            guard outline.selectedRow > 0,
                  let cell = outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? NSTableCellView,
                  let field = cell.textField as? InlineSessionNameField else { return false }
            field.onFinish = { _, _ in window.makeFirstResponder(outline) }
            if field.beginRenaming(title: "Session") { renames += 1; return true }
            return false
        }
        func pump() {
            let until = Date().addingTimeInterval(0.08)
            while Date() < until {
                if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { app.sendEvent(event) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
        }
        func click(_ row: Int, count: Int = 1, x: CGFloat = 40, modifiers: NSEvent.ModifierFlags = [], afterMouseDown: (() -> Void)? = nil) {
            let location = outline.convert(NSPoint(x: x, y: outline.rect(ofRow: row).midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
            }
            app.postEvent(event(.leftMouseUp), atStart: true)
            outline.mouseDown(with: event(.leftMouseDown))
            afterMouseDown?()
            pump()
        }
        func cancel() {
            guard let editor = window.firstResponder as? NSTextView else { preconditionFailure("Expected inline editor") }
            editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            pump()
        }
        pump()
        outline.deselectAll(nil)
        click(1)
        precondition(opens == [1], "A click on a session must show it. opens=\(opens)")
        precondition(outline.selectedRow == 1 && renames == 0, "First click must select, not rename. row=\(outline.selectedRow), renames=\(renames), key=\(window.isKeyWindow), active=\(app.isActive)")
        click(1)
        precondition(renames == 1 && opens == [1], "Clicking the selected label must edit it, not show it again")
        cancel()
        click(2)
        precondition(outline.selectedRow == 2 && renames == 1 && opens == [1, 2], "Clicking another session must show it, not rename it")
        click(2, count: 2)
        precondition(renames == 2, "A repeated click must rename, not open the terminal")
        cancel()
        click(0); click(0)
        precondition(renames == 2, "Project clicks must not rename sessions")
        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        click(2, x: 110)
        click(2, x: 280)
        precondition(renames == 2, "Whitespace inside or outside the label must not start editing")
        click(2, modifiers: .shift)
        precondition(renames == 2, "Modified clicks must keep native selection behavior")
        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        click(2, afterMouseDown: { outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false) })
        precondition(renames == 2, "A changed selection must cancel pending renaming")
        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        click(2, afterMouseDown: {
            tree.items[2] = NSObject()
            outline.reloadData()
            outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        })
        precondition(renames == 2, "A refreshed item at the same row must not inherit the old rename request")
        window.close()
        print("PASS: a click shows the session; native first-click selection, selected-label renaming, repeat click, project/whitespace/modifier exclusions, selection/refresh cancellation (no sessions touched)")
    }
}
