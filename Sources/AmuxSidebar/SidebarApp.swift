import AppKit
import Foundation
import AmuxProtocol
import AmuxTerminal
import os

private let logger = Logger(subsystem: "co.dbrll.amux", category: "app")

private struct SidebarDragItem: Codable {
    enum Kind: String, Codable { case project, session }
    var kind: Kind
    var id: String
    var project: String?
}
private final class Project: NSObject {
    let path: String
    var sessions: [Session] = []
    var title: String
    init(_ path: String, _ title: String? = nil) { self.path = path; self.title = title ?? URL(fileURLWithPath: path).lastPathComponent }
}
private final class Session: NSObject {
    let id: String
    let project: String
    var title: String
    init(_ id: String, _ project: String, _ title: String? = nil) {
        self.id = id; self.project = project; self.title = title ?? id
    }
}

@MainActor
private final class AppDelegate: PanelApplicationDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation {
    private var window: NSWindow!
    private var outline: SessionOutlineView!
    private var renamingItem: NSObject?
    private var projectContextMenu: NSMenu!
    private var sessionContextMenu: NSMenu!
    private var emptyContextMenu: NSMenu!
    private var contextItem: NSObject?
    private var refreshingOutline = false
    private var draggingSidebarItem = false
    private var choosingProject = false
    private let sidebarDragType = NSPasteboard.PasteboardType("co.dbrll.amux.sidebar-item")
    private var projects: [Project] = []
    private var terminalConnections: [ViewerConnection] = []
    private let identity = SidebarIdentity()
    /// Quitting by itself (no tab left, no host) closes nothing; quit by the user, it closes its tabs.
    private var quittingQuietly = false
    private var refreshInFlight = false
    private var sessionCount: Int?
    private var hasSeenViewer = false
    private var noViewerSince: Date?
    /// Kept by the host: a remote sidebar shows the remote machine's order and names.
    private var sidebarState = SidebarState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory); NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.mainMenu = makeSidebarMenu(target: self, newSession: #selector(addSession(_:)), newProject: #selector(addProject), openSession: #selector(openSession), closeProject: #selector(closeProject(_:)))
        do { _ = try HostConnection.callWhenReady(RPCRequest(action: .list)) }
        catch {
            showError("The amux host is not running. Run amux setup in a terminal.\n\n\(error.localizedDescription)")
            quittingQuietly = true; NSApp.terminate(nil); return
        }
        buildWindow()
        refreshSessions(); refreshViewers()
        let needsProject = SidebarSessionPolicy.needsProjectAtLaunch(sessionCount: sessionCount)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshInBackground() }
        }
        DistributedNotificationCenter.default().addObserver(forName: SingleInstance.showNotification, object: HostRPC.support.path, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.bringForward() }
        }
        bringForward()
        logger.info("sidebar launched")
        if needsProject {
            DispatchQueue.main.async { [weak self] in self?.addProject() }
        }
    }

    /// amux is either running or not: quitting the sidebar stops the tabs it drives. Sessions stay.
    func applicationWillTerminate(_ notification: Notification) {
        guard !quittingQuietly else { return }
        refreshViewers()
        for viewer in terminalConnections { _ = try? HostRPC.call(RPCRequest(action: .viewerClose, viewer: viewer.name)) }
    }

    /// Launched from a terminal, macOS may refuse to activate us; still show the window on top.
    private func bringForward() {
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }
    private func buildWindow() {
        window = makeSidebarWindow()
        lifecyclePanel = window; window.delegate = self
        window.title = "amux (\(identity.title))"; window.minSize = NSSize(width: 280, height: 420); window.maxSize = NSSize(width: 500, height: 1400)
        let root = NSView(); root.translatesAutoresizingMaskIntoConstraints = false; window.contentView = root
        outline = SessionOutlineView()
        outline.renameSelected = { [weak self] in
            guard let self else { return false }
            return self.beginRenaming(at: self.outline.selectedRow)
        }
        outline.openClicked = { [weak self] row in
            guard let self, self.outline.item(atRow: row) is Session else { return }
            self.openSession()
        }
        outline.headerView = nil; outline.rowHeight = 27; outline.indentationPerLevel = 14
        outline.dataSource = self; outline.delegate = self; outline.allowsMultipleSelection = false
        outline.registerForDraggedTypes([sidebarDragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        let menus = makeSidebarContextMenus(target: self, openInNewTab: #selector(openInNewTab), renameSession: #selector(renameSession), renameProject: #selector(renameProject), closeSession: #selector(closeSession), closeProject: #selector(closeProject(_:)), newSession: #selector(addSession(_:)), newProject: #selector(addProject))
        projectContextMenu = menus.project; sessionContextMenu = menus.session; emptyContextMenu = menus.empty
        outline.contextMenuForRow = { [weak self] row in
            guard let self else { return nil }
            guard row >= 0 else { self.contextItem = nil; return self.emptyContextMenu }
            self.contextItem = self.outline.item(atRow: row) as? NSObject
            if self.contextItem is Project { return self.projectContextMenu }
            if self.contextItem is Session { return self.sessionContextMenu }
            return nil
        }
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree")); col.title = "Projects / Sessions"; col.width = 300
        outline.addTableColumn(col); outline.outlineTableColumn = col
        let scroll = SidebarScrollView(); scroll.documentView = outline; scroll.hasVerticalScroller = true; scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.emptyContextMenu = { [weak self] in
            self?.contextItem = nil
            return self?.emptyContextMenu
        }
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        if let frame = NSScreen.main?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: frame.maxX - window.frame.width - 16, y: frame.midY - window.frame.height / 2))
        } else { window.center() }
        window.makeKeyAndOrderFront(nil)
    }
    private var canRefresh: Bool { !draggingSidebarItem && !choosingProject && renamingItem == nil }

    private nonisolated static func fetchViewers() throws -> [ViewerConnection] {
        try JSONDecoder().decode([ViewerConnection].self, from: Data(HostRPC.call(RPCRequest(action: .viewerList)).output.utf8)).filter(\.active)
    }

    /// Periodic refresh: host requests run off the main thread, so a busy host never freezes the panel.
    private func refreshInBackground() {
        guard canRefresh, !refreshInFlight else { return }
        refreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let sessions = Result { try HostRPC.call(RPCRequest(action: .list)).output }
            let viewers = Result { try Self.fetchViewers() }
            Task { @MainActor in
                guard let self else { return }
                self.refreshInFlight = false
                // The user may have started editing or dragging meanwhile.
                guard self.canRefresh else { return }
                self.applySessions(sessions); self.applyViewers(viewers)
            }
        }
    }

    private func refreshSessions() { applySessions(Result { try HostRPC.call(RPCRequest(action: .list)).output }) }
    private func refreshViewers() { applyViewers(Result { try Self.fetchViewers() }) }

    private func applySessions(_ result: Result<String, Error>) {
        do {
            let text = try result.get()
            reloadSidebarState()
            let expanded = Set(projects.filter { outline.isItemExpanded($0) }.map(\.path))
            var grouped: [String: Project] = [:]
            for path in sidebarState.projectPaths { grouped[path] = Project(path, sidebarState.projectTitle(path)) }
            var foundSessions = 0
            for live in ZmxList.parse(text) where live.name.hasPrefix(Naming.sessionPrefix) {
                foundSessions += 1
                let path = live.cwd
                guard path.hasPrefix("/"), !sidebarState.closedProjectPaths.contains(path) else { continue }
                let p = grouped[path] ?? Project(path, sidebarState.projectTitle(path)); grouped[path] = p
                p.sessions.append(Session(live.name, path, sidebarState.sessionTitles[live.name]))
            }
            sessionCount = foundSessions
            let previousState = sidebarState
            sidebarState.reconcile(projects: Array(grouped.keys), sessions: grouped.mapValues { $0.sessions.map(\.id) })
            let updated = sidebarState.projectPaths.compactMap { grouped[$0] }
            for project in updated {
                sidebarState.assignDefaultSessionTitles(in: project.path, available: project.sessions.map(\.id))
                for session in project.sessions {
                    if let title = sidebarState.sessionTitles[session.id] { session.title = title }
                }
                let byID = Dictionary(uniqueKeysWithValues: project.sessions.map { ($0.id, $0) })
                project.sessions = sidebarState.orderedSessions(in: project.path, available: project.sessions.map(\.id)).compactMap { byID[$0] }
            }
            if sidebarState != previousState { saveSidebarState() }
            let snapshot: ([Project]) -> String = { items in items.map { $0.path + "=" + $0.title + "|" + $0.sessions.map { "\($0.id)=\($0.title)" }.joined(separator: ",") }.joined(separator: "\n") }
            let changed = snapshot(projects) != snapshot(updated)
            // NSOutlineView retains item identities. Do not replace its backing objects
            // unless we also reload the tree.
            if changed {
                let selected = selectedOutlineIdentity()
                refreshingOutline = true
                projects = updated
                outline.reloadData()
                projects.forEach { if expanded.contains($0.path) || expanded.isEmpty { outline.expandItem($0) } }
                restoreOutlineSelection(selected)
                refreshingOutline = false
            }
            if changed {
                let visibleCount = projects.reduce(0) { $0 + $1.sessions.count }
                logger.info("sidebar refreshed visible=\(visibleCount)")
            }
        } catch { logger.error("session refresh failed: \(error.localizedDescription, privacy: .public)") }
    }
    private func applyViewers(_ result: Result<[ViewerConnection], Error>) {
        do {
            let active = try result.get().filter { identity.owns($0.name) }
            terminalConnections = active
            if !active.isEmpty { hasSeenViewer = true; noViewerSince = nil }
            else if hasSeenViewer {
                if noViewerSince == nil { noViewerSince = Date() }
                if let since = noViewerSince, Date().timeIntervalSince(since) >= 5 {
                    quittingQuietly = true; NSApp.terminate(nil); return
                }
            }
        } catch { logger.error("viewer refresh failed: \(error.localizedDescription, privacy: .public)") }
    }
    private func itemIdentity(_ item: Any?) -> String? {
        if let project = item as? Project { return "project:" + project.path }
        if let session = item as? Session { return "session:" + session.id }
        return nil
    }
    private func restoreOutlineSelection(_ identity: String?) {
        if let identity, let row = (0..<outline.numberOfRows).first(where: { itemIdentity(outline.item(atRow: $0)) == identity }) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { outline.deselectAll(nil) }
    }
    private func selectedOutlineIdentity() -> String? {
        guard outline.selectedRow >= 0 else { return nil }
        return itemIdentity(outline.item(atRow: outline.selectedRow))
    }
    private func reloadOutlineWithoutSelecting() {
        let selected = selectedOutlineIdentity()
        refreshingOutline = true
        outline.reloadData()
        restoreOutlineSelection(selected)
        refreshingOutline = false
    }
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard renamingItem == nil else { return nil }
        let payload: SidebarDragItem
        if let project = item as? Project {
            payload = SidebarDragItem(kind: .project, id: project.path, project: nil)
        } else if let session = item as? Session {
            payload = SidebarDragItem(kind: .session, id: session.id, project: session.project)
        } else { return nil }
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        let writer = NSPasteboardItem(); writer.setData(data, forType: sidebarDragType)
        return writer
    }
    private func draggedItem(_ info: NSDraggingInfo) -> SidebarDragItem? {
        guard let source = info.draggingSource as? NSOutlineView, source === outline,
              let data = info.draggingPasteboard.data(forType: sidebarDragType) else { return nil }
        return try? JSONDecoder().decode(SidebarDragItem.self, from: data)
    }
    private func dropTarget(_ dragged: SidebarDragItem, item: Any?, index: Int) -> (Project?, Int)? {
        if dragged.kind == .project {
            guard projects.contains(where: { $0.path == dragged.id }) else { return nil }
            if item == nil, (0...projects.count).contains(index) { return (nil, index) }
            if let project = item as? Project,
               let position = projects.firstIndex(where: { $0.path == project.path }) {
                return (nil, index == NSOutlineViewDropOnItemIndex || index == 0 ? position : position + 1)
            }
            if let session = item as? Session,
               let position = projects.firstIndex(where: { $0.path == session.project }) { return (nil, position + 1) }
            return nil
        }
        let parent: Project
        let position: Int
        if let project = item as? Project {
            parent = project
            position = index == NSOutlineViewDropOnItemIndex ? project.sessions.count : index
        } else if let session = item as? Session, index == NSOutlineViewDropOnItemIndex,
                  let project = projects.first(where: { $0.path == session.project }),
                  let child = project.sessions.firstIndex(where: { $0.id == session.id }) {
            parent = project; position = child
        } else { return nil }
        guard dragged.project == parent.path, parent.sessions.contains(where: { $0.id == dragged.id }),
              (0...parent.sessions.count).contains(position) else { return nil }
        return (parent, position)
    }
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let dragged = draggedItem(info), let (parent, position) = dropTarget(dragged, item: item, index: index) else { return [] }
        outlineView.setDropItem(parent, dropChildIndex: position)
        return .move
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let dragged = draggedItem(info), let (parent, position) = dropTarget(dragged, item: item, index: index) else { return false }
        let previous = sidebarState
        let moved: Bool
        if dragged.kind == .project {
            moved = sidebarState.moveProject(dragged.id, to: position)
        } else if let parent, let source = dragged.project {
            moved = sidebarState.moveSession(dragged.id, from: source, to: parent.path,
                                            insertionIndex: position, visibleIDs: parent.sessions.map(\.id))
        } else { return false }
        guard moved, saveSidebarState() else { sidebarState = previous; return false }
        refreshSessions()
        return true
    }
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        draggingSidebarItem = true
    }
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        draggingSidebarItem = false
        refreshSessions(); refreshViewers()
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let p = item as? Project { return p.sessions.count }; return projects.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let p = item as? Project { return p.sessions[index] }; return projects[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Project }
    func outlineView(_ view: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let cell = NSTableCellView()
        let text: String
        if let p = item as? Project { text = p.title }
        else if let s = item as? Session { text = s.title }
        else { return nil }
        let label = InlineSessionNameField(labelWithString: text); label.lineBreakMode = .byTruncatingMiddle; label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label); cell.textField = label
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(addSession(_:)) || menuItem.action == #selector(addProject) {
            let contextual = menuItem.menu === projectContextMenu || menuItem.menu === emptyContextMenu
            let validProject = menuItem.action != #selector(addSession(_:)) || menuItem.menu !== projectContextMenu || contextItem is Project
            return outline != nil && (contextual || window?.isKeyWindow == true) && !choosingProject && !draggingSidebarItem && renamingItem == nil && validProject
        }
        if menuItem.action == #selector(openSession) {
            return window?.isKeyWindow == true && !draggingSidebarItem && renamingItem == nil && outline.selectedRow >= 0 && outline.item(atRow: outline.selectedRow) is Session
        }
        if menuItem.action == #selector(closeProject(_:)) {
            guard let outline else { return false }
            let contextual = menuItem.menu === projectContextMenu
            let project = contextual ? contextItem as? Project : (outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? Project : nil)
            return (contextual || window?.isKeyWindow == true) && renamingItem == nil && !draggingSidebarItem && project != nil
        }
        guard renamingItem == nil else { return false }
        if menuItem.action == #selector(renameProject) { return outline.contextRow >= 0 && contextItem is Project }
        return outline.contextRow >= 0 && contextItem is Session
    }
    @objc private func openSession() {
        guard !refreshingOutline, !draggingSidebarItem, renamingItem == nil, outline.selectedRow >= 0, let s = outline.item(atRow: outline.selectedRow) as? Session else { return }
        refreshViewers()
        guard let destination = SidebarSessionPolicy.terminal(for: s.id, preferred: identity.viewer, connections: terminalConnections) else {
            showError("Open a terminal and run amux.")
            return
        }
        // Already on screen there: only bring that tab forward, without reattaching.
        if let shown = terminalConnections.first(where: { $0.name == destination && $0.session == s.id }) {
            activateTerminal(for: ViewerState(name: shown.name, session: shown.session, project: shown.project, generation: 0,
                                              pid: shown.pid, terminal: shown.terminal))
            return
        }
        do {
            let reply = try HostRPC.call(RPCRequest(action: .viewerSelect, viewer: destination, session: s.id, project: s.project))
            let viewer = try JSONDecoder().decode(ViewerState.self, from: Data(reply.output.utf8))
            refreshViewers(); activateTerminal(for: viewer)
        } catch { showError(error.localizedDescription) }
    }
    /// A secondary viewer in a new tab of the amux tab's terminal (Terminal.app otherwise).
    @objc private func openInNewTab() {
        guard outline.contextRow >= 0, let session = contextItem as? Session else { return }
        refreshViewers()
        let viewer = terminalConnections.first { $0.name == identity.viewer } ?? terminalConnections.first
        let (bundle, id, cwd, remote) = ((viewer?.terminal ?? identity.terminal)?.bundleIdentifier, session.id, session.project, identity.remote)
        DispatchQueue.global(qos: .userInitiated).async {
            do { try TerminalScripting.openTab(session: id, cwd: cwd, remote: remote, in: bundle) }
            catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    let alert = NSAlert(); alert.messageText = "amux"; alert.informativeText = "Could not open a terminal tab: \(message)"
                    alert.runModal()
                }
            }
        }
    }
    @objc private func renameSession() { renameContextItem() }
    @objc private func renameProject() { renameContextItem() }
    private func renameContextItem() {
        guard outline.contextRow >= 0, let item = contextItem,
              let row = (0..<outline.numberOfRows).first(where: { itemIdentity(outline.item(atRow: $0)) == itemIdentity(item) }) else { return }
        _ = beginRenaming(at: row)
    }
    /// Inline renaming of a session or a project. Names are the sidebar's only: folders and
    /// sessions keep theirs.
    @discardableResult private func beginRenaming(at row: Int) -> Bool {
        guard renamingItem == nil, !draggingSidebarItem, row >= 0, let item = outline.item(atRow: row) as? NSObject,
              item is Session || item is Project else { return false }
        outline.scrollRowToVisible(row)
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField as? InlineSessionNameField else { return false }
        renamingItem = item
        field.onFinish = { [weak self] title, returnFocus in
            guard let self else { return }
            self.renamingItem = nil
            if let title {
                // Only change this title, preserving any external ordering updates made during editing.
                self.reloadSidebarState()
                let previous = self.sidebarState
                if let session = item as? Session { self.sidebarState.sessionTitles[session.id] = title }
                if let project = item as? Project { self.sidebarState.renameProject(project.path, to: title) }
                if self.saveSidebarState() {
                    (item as? Session)?.title = title
                    if let project = item as? Project { project.title = self.sidebarState.projectTitle(project.path) }
                } else { self.sidebarState = previous; NSSound.beep() }
            }
            self.reloadOutlineWithoutSelecting()
            if returnFocus { self.window.makeFirstResponder(self.outline) }
        }
        let current = (item as? Session)?.title ?? (item as? Project)?.title ?? ""
        if field.beginRenaming(title: current) { return true }
        renamingItem = nil
        return false
    }
    @objc private func closeSession() {
        guard outline.contextRow >= 0, let session = contextItem as? Session else { return }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Close “\(session.title)”?"
        confirm.informativeText = "Its shell and everything running in it, including agents, will be stopped. This cannot be undone."
        confirm.addButton(withTitle: "Close Session").hasDestructiveAction = true
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        do {
            _ = try HostRPC.call(RPCRequest(action: .kill, name: session.id))
            reloadSidebarState()
            sidebarState.forgetSession(session.id)
            saveSidebarState()
            refreshSessions(); refreshViewers()
        } catch { showError(error.localizedDescription) }
    }
    @objc private func closeProject(_ sender: NSMenuItem) {
        guard let outline else { return }
        let project = sender.menu === projectContextMenu ? contextItem as? Project : (outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? Project : nil)
        guard renamingItem == nil, !draggingSidebarItem, let project else { return }
        reloadSidebarState()
        let previous = sidebarState
        sidebarState.closeProject(project.path)
        guard saveSidebarState() else { sidebarState = previous; NSSound.beep(); return }
        projects.removeAll { $0.path == project.path }
        reloadOutlineWithoutSelecting()
    }
    /// Pick up title or order changes written by another panel instance.
    private func reloadSidebarState() {
        if let reply = try? HostRPC.call(RPCRequest(action: .sidebarLoad)),
           let saved = try? JSONDecoder().decode(SidebarState.self, from: Data(reply.output.utf8)) { sidebarState = saved }
    }
    @discardableResult private func saveSidebarState() -> Bool {
        do {
            let state = String(decoding: try JSONEncoder().encode(sidebarState), as: UTF8.self)
            _ = try HostRPC.call(RPCRequest(action: .sidebarSave, state: state))
            return true
        } catch {
            logger.error("sidebar state save failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
    /// A new project starts with a session: an empty project has nothing to show.
    @objc private func addProject() {
        guard let project = chooseProject(), project.sessions.isEmpty else { return }
        createSession(in: project)
    }
    private func chooseProject() -> Project? {
        guard !choosingProject else { return nil }
        choosingProject = true
        defer { choosingProject = false }
        guard let url = identity.remote.map({ askRemoteFolder(on: $0) }) ?? chooseLocalFolder() else { return nil }
        if let existing = projects.first(where: { $0.path == url.path }) { selectProject(existing); return existing }
        let project = Project(url.path)
        let previous = sidebarState
        sidebarState.openProject(url.path)
        guard saveSidebarState() else { sidebarState = previous; return nil }
        projects.append(project); reloadOutlineWithoutSelecting(); selectProject(project)
        return project
    }
    private func chooseLocalFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = "New Project"; panel.prompt = "Add"
        return panel.runModal() == .OK ? panel.url : nil
    }
    /// The folder picker only knows this Mac: on a remote machine, the path is typed.
    private func askRemoteFolder(on destination: String) -> URL? {
        let alert = NSAlert()
        alert.messageText = "New Project on \(destination)"
        alert.informativeText = "Full path of an existing folder on \(destination)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "/Users/name/Developer/project"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let path = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else {
            if !path.isEmpty { showError("Type a full path, starting with /.") }
            return nil
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }
    private func selectProject(_ project: Project) {
        outline.expandItem(project)
        let row = outline.row(forItem: project)
        if row >= 0 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
        window.makeFirstResponder(outline)
    }
    @objc private func addSession(_ sender: Any?) {
        let project: Project
        let selected = outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) : nil
        if let item = sender as? NSMenuItem, item.menu === projectContextMenu {
            guard let clicked = contextItem as? Project, let current = projects.first(where: { $0.path == clicked.path }) else { return }
            project = current
        }
        else if let s = selected as? Session, let p = projects.first(where: { $0.path == s.project }) { project = p }
        else if let p = selected as? Project { project = p }
        else if projects.count == 1 { project = projects[0] }
        else { guard let chosen = chooseProject() else { return }; project = chosen }
        createSession(in: project)
    }
    private func createSession(in project: Project) {
        do {
            let id = Naming.newSessionName()
            _ = try HostRPC.call(RPCRequest(action: .create, name: id, cwd: project.path))
            refreshSessions()
            if let parent = projects.first(where: { $0.path == project.path }) { outline.expandItem(parent) }
            if let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? Session)?.id == id }) {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                refreshViewers()
                if !terminalConnections.isEmpty { openSession() }
            }
        } catch { showError(error.localizedDescription) }
    }
    /// The viewer's very tab when the terminal can be scripted, else its application.
    private func activateTerminal(for viewer: ViewerState) {
        // A remote viewer does not know this Mac's terminal: `amux remote` told us.
        let terminal = viewer.terminal ?? identity.terminal
        DispatchQueue.global(qos: .userInitiated).async {
            if let terminal, TerminalScripting.focus(terminal) { return }
            Task { @MainActor in
                if !TerminalIntegration.activate(terminal, viewerPID: viewer.pid) {
                    logger.warning("could not activate terminal for viewer=\(viewer.name, privacy: .public)")
                }
            }
        }
    }
    private func showError(_ message: String) { let alert = NSAlert(); alert.messageText = "amux"; alert.informativeText = message; alert.runModal() }
}

/// `amux sidebar`: the AppKit panel, started detached by `amux`. One per support directory.
@MainActor
public enum SidebarApp {
    private static var delegate: AppDelegate?
    public static func run() -> Never {
        guard SingleInstance.acquire() else { exit(0) }
        let app = NSApplication.shared; let d = AppDelegate(); delegate = d; app.delegate = d; app.run()
        exit(0)
    }
}
