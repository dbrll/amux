import AppKit

@MainActor
private final class MenuTarget: NSObject, NSMenuItemValidation {
    var sessions = 0
    var projects = 0
    var opened = 0
    var closedProjects = 0
    var commandsEnabled = true
    @objc func newSession(_ sender: Any?) { sessions += 1 }
    @objc func newProject(_ sender: Any?) { projects += 1 }
    @objc func openSession(_ sender: Any?) { opened += 1 }
    @objc func closeProject(_ sender: Any?) { closedProjects += 1 }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { commandsEnabled }
}

@main @MainActor
private struct SidebarMenuTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let target = MenuTarget()
        let menu = makeSidebarMenu(target: target, newSession: #selector(MenuTarget.newSession(_:)), newProject: #selector(MenuTarget.newProject(_:)), openSession: #selector(MenuTarget.openSession(_:)), closeProject: #selector(MenuTarget.closeProject(_:)))
        app.mainMenu = menu
        let appMenu = menu.items[0].submenu!
        precondition(appMenu.items.map(\.title) == ["Quit amux"], "No installation commands in the panel")
        let fileMenu = menu.items[1].submenu!
        precondition(fileMenu.title == "File")
        precondition(Array(fileMenu.items.prefix(3)).map(\.title) == ["New Session", "New Project…", "Open in Terminal"])
        let closeIndex = fileMenu.items.firstIndex { $0.title == "Close Project" }!
        precondition(fileMenu.items[closeIndex].keyEquivalent.isEmpty)
        fileMenu.performActionForItem(at: closeIndex)
        precondition(target.closedProjects == 1)
        func event(_ key: String, command: Bool = true) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? [.command] : [],
                            timestamp: 0, windowNumber: 0, context: nil, characters: key,
                            charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "t" ? 17 : (key == "o" ? 31 : 45))!
        }
        menu.update()
        precondition(menu.performKeyEquivalent(with: event("t")))
        precondition(target.sessions == 1 && target.projects == 0, "Cmd-T must create only a session")
        precondition(menu.performKeyEquivalent(with: event("n")))
        precondition(target.sessions == 1 && target.projects == 1, "Cmd-N must create only a project")
        precondition(menu.performKeyEquivalent(with: event("o")))
        precondition(target.opened == 1, "Cmd-O must open the selected session")
        _ = menu.performKeyEquivalent(with: event("o", command: false))
        precondition(target.opened == 1, "Plain O must not open a session")
        _ = menu.performKeyEquivalent(with: event("t", command: false))
        _ = menu.performKeyEquivalent(with: event("n", command: false))
        precondition(target.sessions == 1 && target.projects == 1, "Plain typing must not create anything")
        target.commandsEnabled = false
        menu.items[1].submenu!.update()
        _ = menu.performKeyEquivalent(with: event("t"))
        _ = menu.performKeyEquivalent(with: event("n"))
        _ = menu.performKeyEquivalent(with: event("o"))
        precondition(target.opened == 1 && target.sessions == 1 && target.projects == 1, "Disabled commands must not fire")
        print("PASS: native AppKit Close Project and Cmd-T/Cmd-N/Cmd-O routing; plain typing ignored; disabled commands do not fire (no sessions or folders created)")
    }
}
