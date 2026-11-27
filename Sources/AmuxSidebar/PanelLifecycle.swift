import AppKit

@MainActor
func makeSidebarWindow() -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.level = .normal
    window.collectionBehavior = []
    return window
}

/// Utility panels do not count as ordinary application windows. In particular,
/// dismissing an AppKit menu must never trigger last-window automatic termination.
@MainActor
class PanelApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var lifecyclePanel: NSWindow?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === lifecyclePanel else { return }
        NSApp.terminate(nil)
    }
}
