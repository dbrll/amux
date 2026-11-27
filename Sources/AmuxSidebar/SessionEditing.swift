import AppKit

@MainActor
final class SessionOutlineView: NSOutlineView {
    var renameSelected: (() -> Bool)?
    /// A plain click on a row that does not start renaming.
    var openClicked: ((Int) -> Void)?
    var contextMenuForRow: ((Int) -> NSMenu?)?
    private(set) var contextRow = -1
    private var renameClick: (row: Int, item: NSObject)?
    private var clickGeneration = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureClickActions()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureClickActions()
    }
    private func configureClickActions() {
        target = self
        action = #selector(clickedLabel)
        doubleAction = #selector(clickedLabel)
    }

    override func mouseDown(with event: NSEvent) {
        clickGeneration += 1
        renameClick = nil
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if window?.isKeyWindow == true, modifiers.isEmpty, row >= 0, row == selectedRow,
           let item = item(atRow: row) as? NSObject,
           let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
           let label = cell.textField, !label.isEditable {
            var textBounds = label.bounds
            textBounds.size.width = min(textBounds.width, label.cell?.cellSize.width ?? textBounds.width)
            if textBounds.contains(label.convert(event.locationInWindow, from: nil)) { renameClick = (row, item) }
        }
        defer { renameClick = nil }
        super.mouseDown(with: event)
    }

    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: NSDraggingSource) -> NSDraggingSession {
        clickGeneration += 1
        renameClick = nil
        return super.beginDraggingSession(with: items, event: event, source: source)
    }

    @objc private func clickedLabel() {
        guard let candidate = renameClick else {
            if clickedRow >= 0 { openClicked?(clickedRow) }
            return
        }
        renameClick = nil
        let generation = clickGeneration
        // Begin editing after AppKit finishes mouse tracking. Do not edit a new
        // selection, a different item after refresh, or the end of a drag.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.clickGeneration == generation, self.selectedRow == candidate.row,
                  self.item(atRow: candidate.row) as? NSObject === candidate.item else { return }
            _ = self.renameSelected?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextRow = row(at: convert(event.locationInWindow, from: nil))
        return contextMenuForRow?(contextRow)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty,
           renameSelected?() == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class SidebarScrollView: NSScrollView {
    var emptyContextMenu: (() -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? { emptyContextMenu?() }
}

@MainActor
final class InlineSessionNameField: NSTextField, NSTextFieldDelegate {
    private(set) var isRenaming = false
    private var displayValue = ""
    // nil means cancellation (including an empty name). The flag requests list focus
    // only for Enter/Escape, never when the user clicks another control.
    var onFinish: ((String?, Bool) -> Void)?

    func beginRenaming(title: String) -> Bool {
        guard !isRenaming, let window else { return false }
        displayValue = stringValue
        delegate = self
        isRenaming = true
        isEditable = true; isSelectable = true; isBezeled = true; drawsBackground = true
        stringValue = title
        guard window.makeFirstResponder(self) else {
            finish(nil, returnFocus: false, abort: true)
            return false
        }
        if let editor = currentEditor() as? NSTextView {
            editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        }
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finish(nil, returnFocus: true, abort: true)
            return true
        }
        if commandSelector == #selector(NSTextView.insertNewline(_:)) {
            finish(textView.string, returnFocus: true, abort: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finish(stringValue, returnFocus: false, abort: false)
    }

    private func finish(_ value: String?, returnFocus: Bool, abort: Bool) {
        guard isRenaming else { return }
        isRenaming = false
        if abort { _ = abortEditing() }
        isEditable = false; isSelectable = false; isBezeled = false; drawsBackground = false
        stringValue = displayValue
        let title = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        onFinish?(title?.isEmpty == false ? title : nil, returnFocus)
    }
}
