import AppKit

@MainActor
func makeSidebarContextMenus(target: NSObject, openInNewTab: Selector, renameSession: Selector, renameProject: Selector, closeSession: Selector, closeProject: Selector, newSession: Selector, newProject: Selector) -> (project: NSMenu, session: NSMenu, empty: NSMenu) {
    let project = NSMenu()
    project.addItem(withTitle: "New Session", action: newSession, keyEquivalent: "")
    project.addItem(withTitle: "Rename Project", action: renameProject, keyEquivalent: "")
    let close = project.addItem(withTitle: "Close Project", action: closeProject, keyEquivalent: "")
    close.toolTip = "Remove from sidebar. Sessions keep running."
    let session = NSMenu()
    let open = session.addItem(withTitle: "Open in New Terminal Tab", action: openInNewTab, keyEquivalent: "")
    open.toolTip = "Show this session in its own tab, besides the amux tab."
    session.addItem(.separator())
    session.addItem(withTitle: "Rename Session", action: renameSession, keyEquivalent: "")
    session.addItem(withTitle: "Close Session", action: closeSession, keyEquivalent: "")
    let empty = NSMenu()
    empty.addItem(withTitle: "New Project", action: newProject, keyEquivalent: "")
    (project.items + session.items + empty.items).forEach { $0.target = target }
    return (project, session, empty)
}

@MainActor
func makeSidebarMenu(target: NSObject, newSession: Selector, newProject: Selector, openSession: Selector, closeProject: Selector? = nil) -> NSMenu {
    let main = NSMenu()
    let appItem = NSMenuItem(title: "amux", action: nil, keyEquivalent: ""); main.addItem(appItem)
    let application = NSMenu(title: "amux"); appItem.submenu = application
    let quit = NSMenuItem(title: "Quit amux", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    quit.target = NSApp; quit.keyEquivalentModifierMask = .command
    application.addItem(quit)

    let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: ""); main.addItem(fileItem)
    let file = NSMenu(title: "File"); fileItem.submenu = file
    for (title, action, key) in [("New Session", newSession, "t"), ("New Project…", newProject, "n"), ("Open in Terminal", openSession, "o")] {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target; item.keyEquivalentModifierMask = .command
        file.addItem(item)
    }
    if let closeProject {
        let item = NSMenuItem(title: "Close Project", action: closeProject, keyEquivalent: "")
        item.target = target; item.toolTip = "Remove from sidebar. Sessions keep running."
        file.addItem(item)
    }
    file.addItem(.separator())
    file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

    let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""); main.addItem(editItem)
    let edit = NSMenu(title: "Edit"); editItem.submenu = edit
    for (title, action, key) in [("Cut", #selector(NSText.cut(_:)), "x"),
                                 ("Copy", #selector(NSText.copy(_:)), "c"),
                                 ("Paste", #selector(NSText.paste(_:)), "v"),
                                 ("Select All", #selector(NSText.selectAll(_:)), "a")] {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = .command; edit.addItem(item)
    }
    return main
}
