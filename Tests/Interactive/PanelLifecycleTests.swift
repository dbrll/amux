import AppKit

@MainActor
private final class LifecycleTestDelegate: PanelApplicationDelegate {
    private var panel: NSWindow!
    private var expectedTermination = false
    private var contextMenu: NSMenu?
    private var legacyPolicy: Bool { CommandLine.arguments.contains("--legacy-policy") }

    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        legacyPolicy || super.applicationShouldTerminateAfterLastWindowClosed(sender)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !legacyPolicy { precondition(!applicationShouldTerminateAfterLastWindowClosed(NSApp)) }
        if legacyPolicy {
            panel = NSPanel(contentRect: NSRect(x: 50, y: 50, width: 240, height: 100),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        } else {
            panel = makeSidebarWindow()
            precondition(!(panel is NSPanel), "amux must use a normal window")
            precondition(panel.level == .normal, "amux must not float above other applications")
            precondition(!panel.collectionBehavior.contains(.canJoinAllSpaces), "amux must not follow every desktop")
            precondition(!panel.styleMask.contains(.utilityWindow))
            precondition(NSApp.modalWindow == nil, "amux must not start a modal session")
            panel.setContentSize(NSSize(width: 240, height: 100))
        }
        lifecyclePanel = panel; panel.delegate = self
        panel.title = "amux lifecycle test"
        panel.makeKeyAndOrderFront(nil)
        let start = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.exerciseMenu() }
        }
        RunLoop.main.add(start, forMode: .common)
    }

    private func exerciseMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Test item (no action)", action: nil, keyEquivalent: "")
        contextMenu = menu
        let cancel = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.contextMenu?.cancelTracking() }
        }
        RunLoop.main.add(cancel, forMode: .common)
        menu.popUp(positioning: nil, at: NSPoint(x: 20, y: 20), in: panel.contentView)
        // Allow AppKit's deferred last-window handling to run after menu dismissal.
        let check = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        RunLoop.main.add(check, forMode: .common)
    }

    private func finish() {
        precondition(panel.isVisible, "Main panel disappeared after dismissing menu")
        // Other windows' close notifications must not terminate the panel either.
        let other = NSPanel(contentRect: .zero, styleMask: [.utilityWindow], backing: .buffered, defer: false)
        windowWillClose(Notification(name: NSWindow.willCloseNotification, object: other))
        if legacyPolicy {
            fputs("Legacy policy did not reproduce the dismissal bug on this macOS version\n", stderr)
            exit(2)
        }
        expectedTermination = true
        panel.close() // Only explicitly closing the managed panel terminates the app.
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard expectedTermination else {
            fputs("FAIL: menu dismissal terminated the panel application\n", stderr)
            exit(1)
        }
        print("PASS: dismissing an AppKit context menu keeps the panel alive; closing its main panel terminates the app")
    }
}

@main @MainActor
private struct PanelLifecycleTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = LifecycleTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
