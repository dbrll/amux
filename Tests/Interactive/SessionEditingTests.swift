import AppKit

@MainActor
private final class EditingTree: NSObject, NSOutlineViewDataSource {
    let session = NSObject()
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? 1 : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { session }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
}

@main @MainActor
private struct SessionEditingTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let outline = SessionOutlineView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        let tree = EditingTree()
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("session")))
        outline.dataSource = tree
        outline.reloadData()
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let field = InlineSessionNameField(labelWithString: "Original · viewer")
        field.frame = NSRect(x: 10, y: 100, width: 360, height: 24)
        let other = NSTextField(frame: NSRect(x: 10, y: 140, width: 360, height: 24))
        window.contentView!.addSubview(outline)
        window.contentView!.addSubview(field)
        window.contentView!.addSubview(other)
        window.makeKeyAndOrderFront(nil)
        var results: [String?] = []
        field.onFinish = { title, returnFocus in
            results.append(title)
            if let title { field.stringValue = title + " · viewer" }
            if returnFocus { window.makeFirstResponder(outline) }
        }
        var selectedIsSession = true
        var renameRequests = 0
        outline.renameSelected = {
            guard selectedIsSession else { return false }
            renameRequests += 1
            return field.beginRenaming(title: "Original")
        }
        func enter(_ keyCode: UInt16 = 36) {
            outline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: keyCode)!)
        }
        func replace(_ value: String) -> NSTextView {
            guard let editor = field.currentEditor() as? NSTextView else { preconditionFailure("Missing inline field editor") }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return editor
        }
        window.makeFirstResponder(outline)
        enter()
        precondition(renameRequests == 1 && field.isRenaming, "requests=\(renameRequests), editing=\(field.isRenaming), results=\(results), responder=\(String(describing: window.firstResponder))")
        let editor = field.currentEditor() as! NSTextView
        precondition(editor.string == "Original", "Viewer badge must not be part of the editable name")
        precondition(editor.selectedRange() == NSRange(location: 0, length: 8), "Select the whole name")
        replace("  New name  ").doCommand(by: #selector(NSTextView.insertNewline(_:)))
        precondition(results.count == 1 && results[0] == "New name")
        precondition(!field.isRenaming && !field.isEditable && field.stringValue == "New name · viewer")
        precondition(window.firstResponder === outline, "Enter must return focus to the list, got \(String(describing: window.firstResponder)); accepts=\(outline.acceptsFirstResponder)")

        precondition(field.beginRenaming(title: "New name"))
        replace("Discard me").doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        precondition(results.count == 2 && results[1] == nil && field.stringValue == "New name · viewer")

        precondition(field.beginRenaming(title: "New name"))
        replace("  \t ").doCommand(by: #selector(NSTextView.insertNewline(_:)))
        precondition(results.count == 3 && results[2] == nil, "An empty name must preserve the old title")

        precondition(field.beginRenaming(title: "New name"))
        _ = replace("Committed on blur")
        window.makeFirstResponder(other)
        precondition(results.count == 4 && results[3] == "Committed on blur")
        precondition(other.currentEditor() != nil, "Finishing must not steal focus from the clicked control")

        window.makeFirstResponder(outline)
        enter(76)
        precondition(renameRequests == 2 && field.isRenaming, "Keypad Enter must also start editing")
        (field.currentEditor() as! NSTextView).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        selectedIsSession = false
        enter()
        precondition(renameRequests == 2 && !field.isRenaming, "Projects must not enter session renaming")
        let detached = InlineSessionNameField(labelWithString: "Detached")
        precondition(!detached.beginRenaming(title: "Detached"))
        window.close()
        print("PASS: inline Return/keypad Enter, selected name without badge, commit, Escape, empty name, focus-loss commit, no focus stealing (no sessions touched)")
    }
}
