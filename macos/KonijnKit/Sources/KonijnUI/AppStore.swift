#if os(macOS)
// The app's one piece of state: the running Rust core and its latest
// snapshot, with the big parts fetched only when their version moves.
//
// Every decision is the core's. The store sends inputs, takes snapshots
// when the core says something changed, and makes the native side follow:
// a window per core window (tabs of one group, in the core's order), the
// sidebars, the switcher, menus, notices, and the one-shot requests a
// snapshot carries (focus, rename, reveal, commands for the shell to run).

import AppKit
public import KonijnRust
import KonijnCore
import KonijnEditor

@MainActor
public final class AppStore {
    public private(set) static var shared: AppStore?

    public let core: Core
    private let bridge: HostBridge
    let launch: LaunchArguments

    public private(set) var snapshot: Snapshot
    /// The vault's tree, depth first, and the sidebar's visible rows.
    private(set) var tree: [TreeNode] = []
    private(set) var rows: [SidebarRow] = []
    /// Every command, in the core's order, and by id.
    private(set) var commands: [CommandItem] = []
    private(set) var commandsByID: [String: CommandItem] = [:]
    private(set) var keyTable: [KeyBindingItem] = []
    public private(set) var settings: SettingsSnapshot
    private(set) var notices: [NoticeItem] = []
    private(set) var switcherRows: [SwitcherRow] = []
    /// The vault's links and files for the editors (Swift scan; see
    /// `scanIndex`).
    private(set) var index: VaultIndex?

    /// The note windows by core window id.
    private(set) var windows: [UInt64: NoteWindowController] = [:]
    /// Where the keyboard is, as last told to the core.
    private(set) var focus = Focus(area: .other, inTable: false)
    var switcher: SwitcherPanel?
    /// Settings ▸ Keyboard and the settings pages follow these.
    var onSettingsChanged: [() -> Void] = []
    var onCommandsChanged: [() -> Void] = []

    private var seen = Seen()
    private var menuKey: [String] = []
    private var indexScan: (running: Bool, again: Bool) = (false, false)
    private var started = false

    private struct Seen {
        var tree: UInt64 = 0
        var rows: UInt64 = 0
        var commands: UInt64 = 0
        var keys: UInt64 = 0
        var settings: UInt64 = 0
        var notices: UInt64 = 0
        var switcherRows: UInt64 = 0
        var runRequest: UInt64 = 0
        var reveal: UInt64 = 0
        var sidebarFocus: UInt64 = 0
        var vaultRoot: String?
        var theme: String?
    }

    /// Starts the core (`Core.start` returns at once) and takes the first
    /// snapshot right away: the first `changed()` may come before.
    public static func start(_ launch: LaunchArguments) -> AppStore {
        let store = AppStore(launch)
        shared = store
        store.apply(store.snapshot, initial: true)
        return store
    }

    private init(_ launch: LaunchArguments) {
        self.launch = launch
        bridge = HostBridge()
        // A scripted run starts from the defaults and saves nothing over the
        // user's settings; it opens only the vault it is given.
        let options = StartOptions(support: launch.script != nil ? .ephemeral : .standard,
                                   vault: launch.vault, note: launch.vault == nil ? nil : launch.open)
        core = Core.start(host: bridge, options: options)
        snapshot = core.snapshot()
        settings = core.settings()
    }

    // MARK: - Input

    public func send(_ input: Input) {
        core.send(input: input)
    }

    /// Run a command by id: the core's in the core, the shell's natively.
    /// The editors hand their text over first, so a command that moves to
    /// another note (or quits) has it.
    @discardableResult
    public func run(_ id: String) -> Bool {
        guard let c = commandsByID[id] else { return false }
        switch c.owner {
        case .core:
            flushEditors()
            send(.command(id: id))
            return true
        case .shell:
            return ShellActions.perform(id)
        }
    }

    /// Every editor with unsent changes hands its text over.
    public func flushEditors() {
        for w in windows.values { w.content.flush() }
    }

    // MARK: - Snapshots

    /// How many snapshots were taken (scripts wait for the next one).
    private(set) var refreshes = 0

    func refresh() {
        refreshes += 1
        let next = core.snapshot()
        guard next != snapshot else { return }
        apply(next, initial: false)
    }

    private func apply(_ next: Snapshot, initial: Bool) {
        let old = snapshot
        snapshot = next
        if initial || next.settingsVersion != seen.settings {
            seen.settings = next.settingsVersion
            settings = core.settings()
            settingsChanged()
        }
        if initial || next.keysVersion != seen.keys {
            seen.keys = next.keysVersion
            keyTable = core.keyTable()
        }
        var commandsMoved = false
        if initial || next.commandsVersion != seen.commands {
            seen.commands = next.commandsVersion
            commands = core.commands()
            commandsByID = Dictionary(commands.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            commandsMoved = true
        }
        var treeMoved = false
        if initial || next.sidebar.treeVersion != seen.tree || next.vault?.root != seen.vaultRoot {
            seen.tree = next.sidebar.treeVersion
            tree = core.sidebarTree()
            treeMoved = true
        }
        if next.vault?.root != seen.vaultRoot {
            seen.vaultRoot = next.vault?.root
            index = nil
            for w in windows.values { w.content.editor.resolver = nil }
        }
        if treeMoved { scanIndex() }
        var rowsMoved = false
        if initial || next.sidebar.rowsVersion != seen.rows {
            seen.rows = next.sidebar.rowsVersion
            rows = core.sidebarRows(start: 0, count: next.sidebar.rowCount)
            rowsMoved = true
        }
        if initial || next.noticesVersion != seen.notices {
            seen.notices = next.noticesVersion
            notices = core.notices()
        }
        if initial {
            seen.runRequest = next.runRequest?.serial ?? 0
            seen.reveal = next.sidebar.reveal?.serial ?? 0
            seen.sidebarFocus = next.sidebar.focusRequests
        }
        // Nothing is drawn before the settings, state and shortcuts are read.
        guard next.ready else { return }
        if !started || commandsMoved { rebuildMenusIfNeeded() }
        if commandsMoved { onCommandsChanged.forEach { $0() } }
        syncWindows(next, old: started ? old : nil)
        started = true
        for w in windows.values {
            w.sidebar.update(treeMoved: treeMoved, rowsMoved: rowsMoved)
            w.applySidebarLayout(next.sidebar)
        }
        if let r = next.sidebar.reveal, r.serial != seen.reveal {
            seen.reveal = r.serial
            activeWindow?.sidebar.reveal(r.path)
        }
        if next.sidebar.focusRequests != seen.sidebarFocus {
            seen.sidebarFocus = next.sidebar.focusRequests
            activeWindow?.focusSidebar()
        }
        applySwitcher(next.switcher, old: old.switcher)
        applyNotices()
        if let r = next.runRequest, r.serial != seen.runRequest {
            seen.runRequest = r.serial
            runRequest(r.command)
        }
    }

    // MARK: - Windows

    /// The key note window's controller (the core's active window).
    var activeWindow: NoteWindowController? {
        snapshot.activeWindow.flatMap { windows[$0] }
    }

    /// Note windows in the core's order.
    var orderedWindows: [NoteWindowController] {
        snapshot.windows.compactMap { windows[$0.id] }
    }

    /// Make, update and close windows as the core lists them; bring the
    /// active one forward when the core changed it.
    private func syncWindows(_ next: Snapshot, old: Snapshot?) {
        let ids = Set(next.windows.map(\.id))
        for (id, w) in windows where !ids.contains(id) {
            windows[id] = nil
            w.closeFromCore()
        }
        var made: [UInt64] = []
        for (i, ws) in next.windows.enumerated() {
            if let w = windows[ws.id] {
                w.update(ws)
                continue
            }
            let w = NoteWindowController(store: self, window: ws)
            windows[ws.id] = w
            made.append(ws.id)
            // In the tab group, after its left neighbour (or before its right one).
            let left = next.windows[..<i].reversed().lazy.compactMap { self.windows[$0.id] }.first { $0 !== w }
            let right = next.windows[(i + 1)...].lazy.compactMap { self.windows[$0.id] }.first
            if let left, let lw = left.window, let nw = w.window {
                lw.addTabbedWindow(nw, ordered: .above)
            } else if let right, let rw = right.window, let nw = w.window {
                rw.addTabbedWindow(nw, ordered: .below)
            } else {
                w.showWindow(nil)
            }
            w.update(ws)
        }
        let activeChanged = old == nil || old?.activeWindow != next.activeWindow || made.contains { $0 == next.activeWindow }
        if activeChanged, let id = next.activeWindow, let w = windows[id], let window = w.window {
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
        if !made.isEmpty, let id = next.activeWindow, made.contains(id) {
            windows[id]?.focusEditorSoon()
        }
    }

    /// A window became key (a click, the tab bar): the core makes it active.
    func windowBecameKey(_ w: NoteWindowController) {
        if snapshot.activeWindow != w.id {
            flushEditors()
            send(.window(window: w.id, input: .focused))
        }
        send(.activated)
        updateFocus()
    }

    // MARK: - Focus

    /// Where the keyboard is now, told to the core when it changes (the
    /// Editor-context commands and the palette depend on it).
    func updateFocus() {
        let f = currentFocus()
        guard f != focus else { return }
        focus = f
        send(.focus(focus: f))
    }

    private func currentFocus() -> Focus {
        guard let window = NSApp.keyWindow else { return Focus(area: .other, inTable: false) }
        if window is SwitcherPanel { return Focus(area: .switcher, inTable: false) }
        let responder = window.firstResponder
        if let tv = responder as? EditorTextView {
            return Focus(area: .editor, inTable: tv.model?.inTable ?? false)
        }
        if let w = window.windowController as? NoteWindowController ?? (window.sheetParent?.windowController as? NoteWindowController) {
            return Focus(area: w.focusArea(of: responder), inTable: false)
        }
        if let w = windows.values.first(where: { $0.rename?.owns(window) == true }) {
            _ = w
            return Focus(area: .title, inTable: false)
        }
        return Focus(area: .other, inTable: false)
    }

    // MARK: - Settings

    private func settingsChanged() {
        let theme = launch.appearance ?? settings.theme
        if seen.theme != theme {
            seen.theme = theme
            switch theme {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: NSApp.appearance = nil
            }
        }
        let s = editorSettings
        for w in windows.values { w.content.editor.settings = s }
        if var idx = index, idx.attachmentLocation != settings.attachmentLocation || idx.attachmentsFolder != settings.attachmentsFolder {
            idx.attachmentLocation = settings.attachmentLocation
            idx.attachmentsFolder = settings.attachmentsFolder
            install(idx)
        }
        onSettingsChanged.forEach { $0() }
    }

    /// The editor's settings, from the core's.
    var editorSettings: KonijnCore.Settings {
        var s = KonijnCore.Settings()
        s.vault = settings.vault
        s.theme = settings.theme
        s.textScale = min(max(settings.textScale, 0.5), 2)
        s.readableLineLength = settings.readableLineLength
        s.defaultView = settings.defaultView
        s.autoPair = settings.autoPair
        s.indent = settings.indent
        s.newNoteLocation = settings.newNoteLocation
        s.attachmentLocation = settings.attachmentLocation
        s.attachmentsFolder = settings.attachmentsFolder
        s.serifHeadings = settings.serifHeadings
        return s
    }

    public func edit(_ e: SettingsEdit) {
        send(.settings(edit: e))
    }

    // MARK: - Links and attachments

    /// The editors resolve links, complete `[[` and place pasted files with
    /// a Swift index of the vault's files, scanned off the main thread when
    /// the core's tree changes. (The core has the same index; the FFI does
    /// not offer it yet.)
    private func scanIndex() {
        guard let root = snapshot.vault?.root else { return }
        if indexScan.running {
            indexScan.again = true
            return
        }
        indexScan.running = true
        let url = URL(filePath: root, directoryHint: .isDirectory)
        Task.detached(priority: .utility) {
            let scanned = try? Vault.scan(url).1
            await MainActor.run {
                guard let store = AppStore.shared else { return }
                store.indexScan.running = false
                if var idx = scanned, store.snapshot.vault?.root == root {
                    idx.attachmentLocation = store.settings.attachmentLocation
                    idx.attachmentsFolder = store.settings.attachmentsFolder
                    store.install(idx)
                }
                if store.indexScan.again {
                    store.indexScan.again = false
                    store.scanIndex()
                }
            }
        }
    }

    private func install(_ idx: VaultIndex) {
        let first = index == nil
        index = idx
        for w in windows.values {
            let e = w.content.editor
            e.resolver = idx
            // Links drawn before the index came: as found or not, now.
            if first { e.restyleAll() }
        }
    }

    // MARK: - Menus

    private func rebuildMenusIfNeeded() {
        let key = commands.map { c in
            [c.id, c.name, c.menu.map { "\($0.menu)/\($0.group)/\($0.submenu ?? "")" } ?? "", c.keys.first ?? ""].joined(separator: "|")
        }
        guard key != menuKey else { return }
        menuKey = key
        NSApp.mainMenu = MainMenu.build(self)
    }

    // MARK: - The switcher

    private func applySwitcher(_ s: SwitcherSnapshot?, old: SwitcherSnapshot?) {
        guard let s else {
            if let panel = switcher {
                switcher = nil
                panel.dismiss()
                activeWindow?.focusEditor()
            }
            return
        }
        if s.rowsVersion != seen.switcherRows || old == nil || old?.kind != s.kind {
            seen.switcherRows = s.rowsVersion
            switcherRows = core.switcherRows(start: 0, count: min(s.rowCount, 500))
        }
        let panel: SwitcherPanel
        if let p = switcher {
            panel = p
        } else {
            panel = SwitcherPanel(store: self)
            switcher = panel
        }
        panel.update(s, rows: switcherRows, parent: activeWindow?.window)
    }

    // MARK: - Notices

    /// Notices show in the key window's subtitle, the newest one, while
    /// they last (the core times them out); VoiceOver reads them.
    private var announced: Set<UInt64> = []

    private func applyNotices() {
        for n in notices where !announced.contains(n.id) {
            announced.insert(n.id)
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: n.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        let latest = notices.last
        for w in windows.values { w.showNotice(w.id == snapshot.activeWindow ? latest : nil) }
    }

    // MARK: - Commands the core asks the shell to run

    private func runRequest(_ id: String) {
        guard let c = commandsByID[id] else { return }
        if c.owner == .shell {
            ShellActions.perform(id)
            return
        }
        // A core command on the editor's text and selection.
        guard let w = activeWindow, w.content.runInEditor(id) else {
            NSSound.beep()
            return
        }
    }

    // MARK: - Quitting

    /// The core saved what it had (`Host.quit`).
    func coreQuit() {
        (NSApp.delegate as? AppDelegate)?.coreSaidQuit()
    }

    /// Stops the runtime off the main thread (it waits up to ~20 s for the
    /// last saves), then `done` on the main thread.
    func shutdown(_ done: @escaping @MainActor @Sendable () -> Void) {
        let core = self.core
        DispatchQueue.global(qos: .userInitiated).async {
            core.shutdown()
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }
}
#endif
