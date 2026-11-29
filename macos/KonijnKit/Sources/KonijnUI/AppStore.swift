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
    private let notifier = AgentNotifier()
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
    /// The editors' links: the core's index (`indexVersion` says when it moved).
    private(set) lazy var links = CoreLinks(core: core)
    /// The vault's panes (the inspectors'), in the core's order, and by id.
    private(set) var panes: [PaneItem] = []
    private(set) var panesByID: [UInt64: PaneItem] = [:]
    /// Agents' questions (`Snapshot.approval`): the sheet.
    private(set) lazy var approvals = ApprovalPresenter(store: self)

    /// The note windows by core window id.
    private(set) var windows: [UInt64: NoteWindowController] = [:]
    /// Where the keyboard is, as last told to the core.
    private(set) var focus = Focus(area: .other, inTable: false)
    /// Windows told to the core as focused (a click, the tab bar, AppKit
    /// moving tabs), oldest first, until a snapshot shows the core has
    /// them: a snapshot with an older one is stale, not a request.
    private var focusSent: [(id: UInt64, at: Date)] = []
    var switcher: SwitcherPanel?
    /// Settings ▸ Keyboard and the settings pages follow these.
    var onSettingsChanged: [() -> Void] = []
    var onCommandsChanged: [() -> Void] = []

    private var seen = Seen()
    private var menuKey: [String] = []
    /// The native tab groups as last told to the core (`WindowsArranged`).
    private var arranged: [[UInt64]]?
    private var arrangeScheduled = false
    private var tabObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var started = false

    /// Launched only for a Shortcuts action in the background: the core's
    /// windows are made but not shown (nor grouped into tabs, nor told to
    /// the core as arranged) until `leaveHeadless` — the user brings Konijn
    /// forward, an action shows it, a link opens. See BackgroundLaunch.swift.
    public internal(set) var headless = false
    /// The timer that quits a Konijn nobody saw.
    var idleTimer: Timer?
    /// The bridge's request count when the timer started: a `konijn`
    /// command since keeps a Konijn nobody saw (BackgroundLaunch.swift).
    var idleBridgeRequests: UInt64 = 0
    /// Windows made while headless: in no tab group, never shown.
    var unplaced: Set<UInt64> = []

    private struct Seen {
        var tree: UInt64 = 0
        var rows: UInt64 = 0
        var commands: UInt64 = 0
        var keys: UInt64 = 0
        var settings: UInt64 = 0
        var notices: UInt64 = 0
        var switcherRows: UInt64 = 0
        var runRequest: UInt64 = 0
        var shellRequest: UInt64 = 0
        var reveal: UInt64 = 0
        var sidebarFocus: UInt64 = 0
        var index: UInt64 = 0
        var panes: UInt64 = 0
        var vaultRoot: String?
        var theme: String?
    }

    /// Starts the core (`Core.start` returns at once) and takes the first
    /// snapshot right away: the first `changed()` may come before.
    public static func start(_ launch: LaunchArguments, headless: Bool = false) -> AppStore {
        let store = AppStore(launch)
        shared = store
        store.headless = headless
        store.apply(store.snapshot, initial: true)
        if headless { store.scheduleIdleQuit() }
        return store
    }

    private init(_ launch: LaunchArguments) {
        self.launch = launch
        bridge = HostBridge()
        // A scripted run starts from the defaults and saves nothing over the
        // user's settings; it opens only the vault it is given, and records
        // notifications instead of posting them. Agents' questions are asked
        // here (`approvals`: the sheet), and what the bridge asks of the
        // shell is done here (`shellRequests`: commands run, the editor).
        SystemNotifications.shared.install(recording: launch.script != nil)
        ExternalLinks.recording = launch.script != nil
        let options = StartOptions(support: launch.script != nil ? .ephemeral : .standard,
                                   vault: launch.vault, note: launch.vault == nil ? nil : launch.open, approvals: true,
                                   shellRequests: true)
        core = Core.start(host: bridge, options: options)
        core.setNotifier(notifier: notifier)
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

    /// Every editor with unsent changes hands its text over (the panes' too).
    public func flushEditors() {
        for w in windows.values {
            w.content.flush()
            w.inspector.flush()
        }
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
        }
        // Links drawn as found or not: again, by the index as it is now.
        if !initial, next.indexVersion != seen.index {
            for w in windows.values {
                w.content.editor.restyleAll()
                w.inspector.restyleAll()
            }
        }
        seen.index = next.indexVersion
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
        if initial || next.panesVersion != seen.panes {
            seen.panes = next.panesVersion
            panes = next.paneCount == 0 ? [] : core.panes()
            panesByID = Dictionary(panes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
            // The core (an agent's `konijn app run`) waits for the word.
            let refusal = runRequest(r.command)
            send(.shellAnswered(serial: r.serial, error: refusal, editor: nil))
        }
        if let r = next.shellRequest, r.serial != seen.shellRequest {
            seen.shellRequest = r.serial
            perform(r)
        }
        approvals.update(next.approval, count: next.approvalCount)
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
            unplaced.remove(id)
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
            if headless { unplaced.insert(ws.id) } else { place(w, at: i, in: next.windows) }
            w.update(ws)
        }
        var activeChanged = old == nil || old?.activeWindow != next.activeWindow || made.contains { $0 == next.activeWindow }
        focusSent.removeAll { Date().timeIntervalSince($0.at) > 2 }
        if let id = next.activeWindow, let i = focusSent.lastIndex(where: { $0.id == id }) {
            // The core caught up with our i-th focus; a later one is on its way.
            if i < focusSent.count - 1 { activeChanged = false }
            focusSent.removeFirst(i + 1)
        }
        // Hidden (a background launch): nothing comes forward, and the
        // windows, not in their tab group yet, aren't an arrangement.
        guard !headless else { return }
        if activeChanged, let id = next.activeWindow, let w = windows[id], let window = w.window {
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
        if !made.isEmpty, let id = next.activeWindow, made.contains(id) {
            windows[id]?.focusEditorSoon()
        }
        scheduleArrangement()
    }

    /// A new window in the tab group, after its left neighbour (or before
    /// its right one), else on its own.
    func place(_ w: NoteWindowController, at i: Int, in list: [WindowSnapshot]) {
        let placed = { (o: NoteWindowController) in !self.unplaced.contains(o.id) }
        let left = list[..<i].reversed().lazy.compactMap { self.windows[$0.id] }.first { $0 !== w && placed($0) }
        let right = list[(i + 1)...].lazy.compactMap { self.windows[$0.id] }.first { $0 !== w && placed($0) }
        if let left, let lw = left.window, let nw = w.window {
            lw.addTabbedWindow(nw, ordered: .above)
        } else if let right, let rw = right.window, let nw = w.window {
            rw.addTabbedWindow(nw, ordered: .below)
        } else {
            w.showWindow(nil)
        }
    }

    // MARK: - Tab order

    /// Watch every tab group's windows (a tab dragged, Move Tab to New
    /// Window, Merge All Windows) to tell the core its new order.
    private func observeTabs() {
        var live: Set<ObjectIdentifier> = []
        for w in windows.values {
            guard let group = w.window?.tabGroup else { continue }
            let key = ObjectIdentifier(group)
            live.insert(key)
            if tabObservations[key] == nil {
                tabObservations[key] = group.observe(\.windows, options: []) { _, _ in
                    MainActor.assumeIsolated { AppStore.shared?.scheduleArrangement() }
                }
            }
        }
        for key in tabObservations.keys where !live.contains(key) { tabObservations[key] = nil }
    }

    /// Once AppKit is done moving tabs (one turn of the run loop).
    func scheduleArrangement() {
        guard !arrangeScheduled, !headless else { return }
        arrangeScheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let store = AppStore.shared else { return }
                store.arrangeScheduled = false
                store.observeTabs()
                store.reportArrangement()
            }
        }
    }

    /// The native windows' tabs, one list per window in tab order, when
    /// they differ from what the core was last told.
    private func reportArrangement() {
        let groups = nativeGroups()
        guard !groups.isEmpty, groups != arranged else { return }
        arranged = groups
        send(.windowsArranged(groups: groups))
    }

    func nativeGroups() -> [[UInt64]] {
        var ids: [ObjectIdentifier: UInt64] = [:]
        for (id, w) in windows { if let window = w.window { ids[ObjectIdentifier(window)] = id } }
        var seenGroups: Set<ObjectIdentifier> = []
        var groups: [[UInt64]] = []
        for w in orderedWindows {
            guard let window = w.window else { continue }
            let tabs = window.tabGroup?.windows ?? [window]
            let group = tabs.compactMap { ids[ObjectIdentifier($0)] }
            guard let first = tabs.first, seenGroups.insert(ObjectIdentifier(first)).inserted else { continue }
            if !group.isEmpty { groups.append(group) }
        }
        return groups
    }

    /// A window became key (a click, the tab bar): the core makes it active.
    /// (`Activated`, the app's coming forward, is the app delegate's.)
    func windowBecameKey(_ w: NoteWindowController) {
        if snapshot.activeWindow != w.id || !focusSent.isEmpty {
            flushEditors()
            send(.window(window: w.id, input: .focused))
            focusSent.append((w.id, Date()))
        }
        updateFocus()
        showNotice(noticeShown?.item)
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
        for w in windows.values {
            w.content.editor.settings = s
            w.inspector.settingsChanged(s)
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

    /// Notices show in the key window's subtitle, one at a time and in
    /// order: each stays while the core keeps it (its timeout), and at least
    /// `noticeMinimum` once shown, so a burst queues instead of flashing by.
    /// VoiceOver reads each as it comes.
    static let noticeMinimum: TimeInterval = 1.5
    private var noticesAnnounced: UInt64 = 0
    private var noticeQueue: [NoticeItem] = []
    private(set) var noticeShown: (item: NoticeItem, since: Date)?
    private var noticeTimer: Timer?

    private func applyNotices() {
        for n in notices where n.id > noticesAnnounced {
            noticesAnnounced = n.id
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: n.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            // The same text again (the core gave it a fresh timeout): once.
            noticeQueue.removeAll { $0.text == n.text }
            if let shown = noticeShown, shown.item.text == n.text {
                noticeShown = (n, shown.since)
            } else {
                noticeQueue.append(n)
            }
        }
        advanceNotices()
    }

    private func advanceNotices() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        let live = Set(notices.map(\.id))
        let now = Date()
        if let shown = noticeShown {
            let done = !live.contains(shown.item.id) || !noticeQueue.isEmpty
            let left = Self.noticeMinimum - now.timeIntervalSince(shown.since)
            if done, left > 0 {
                scheduleNotices(after: left)
            } else if done {
                noticeShown = nil
            }
        }
        if noticeShown == nil, !noticeQueue.isEmpty {
            let next = noticeQueue.removeFirst()
            noticeShown = (next, now)
            if !noticeQueue.isEmpty || !live.contains(next.id) { scheduleNotices(after: Self.noticeMinimum) }
        }
        showNotice(noticeShown?.item)
    }

    private func scheduleNotices(after seconds: TimeInterval) {
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { AppStore.shared?.advanceNotices() }
        }
    }

    private func showNotice(_ n: NoticeItem?) {
        for w in windows.values { w.showNotice(w.id == snapshot.activeWindow ? n : nil) }
    }

    // MARK: - Commands the core asks the shell to run

    /// Runs a command the core asks for: nil once it ran, else why not.
    private func runRequest(_ id: String) -> String? {
        guard let c = commandsByID[id] else { return "Konijn has no command “\(id)”" }
        if c.owner == .shell {
            return ShellActions.perform(id) ? nil : "the window couldn’t do it now"
        }
        // A core command on the editor's text and selection (not a pane's:
        // the core runs those on notes).
        if let w = activeWindow, w.inspector.owns(w.window?.firstResponder) {
            NSSound.beep()
            return "the keyboard is in a pane, not in the note’s editor"
        }
        guard let w = activeWindow, w.content.runInEditor(id) else {
            NSSound.beep()
            return "there’s no note’s editor to run it in"
        }
        return nil
    }

    /// What the agents' bridge asks of the shell (`Snapshot.shell_request`),
    /// done once, then answered.
    private func perform(_ r: ShellRequestItem) {
        var refusal: String?
        var state: EditorState?
        switch r.request {
        case .flush:
            flushEditors()
        case let .inspector(shown):
            setInspectorShown(shown)
        case let .editor(window, op):
            if let w = windows[window] {
                switch w.content.perform(op) {
                case let .success(s): state = s
                case let .failure(e): refusal = e.message
                }
            } else {
                refusal = "Konijn has no window \(window)"
            }
        }
        send(.shellAnswered(serial: r.serial, error: refusal, editor: state))
    }

    // MARK: - The inspector

    /// Whether the inspector shows in a window that has something for it:
    /// the user's choice per vault, in the defaults (a scripted run keeps it
    /// for the run only). Until the user shows or hides it, it shows when the
    /// window has panes (`filePanes`), not for Contents and Properties alone.
    func inspectorShown(filePanes: Bool) -> Bool {
        guard let root = snapshot.vault?.root else { return filePanes }
        let (hidden, shown) = inspectorChoices
        if hidden.contains(root) { return false }
        return filePanes || shown.contains(root)
    }

    /// The vaults the user hid the inspector in, and those they showed it in.
    private var inspectorChoices: (hidden: Set<String>, shown: Set<String>) {
        if launch.script != nil { return (scriptInspectorHidden, scriptInspectorShown) }
        let d = UserDefaults.standard
        return (Set(d.stringArray(forKey: Self.inspectorHiddenKey) ?? []), Set(d.stringArray(forKey: Self.inspectorShownKey) ?? []))
    }

    static let inspectorHiddenKey = "KonijnInspectorHiddenVaults"
    static let inspectorShownKey = "KonijnInspectorShownVaults"
    /// The inspector's width as last made (a new window's), this run.
    var inspectorWidth: CGFloat = 300
    private var scriptInspectorHidden: Set<String> = []
    private var scriptInspectorShown: Set<String> = []

    /// The user showed or hid the inspector, for the vault. `apply`: every
    /// window follows now (else the caller's next update).
    func setInspectorShown(_ shown: Bool, apply: Bool = true) {
        guard let root = snapshot.vault?.root else { return }
        let before = inspectorChoices
        var (hidden, shownIn) = before
        if shown {
            hidden.remove(root)
            shownIn.insert(root)
        } else {
            hidden.insert(root)
            shownIn.remove(root)
        }
        if hidden != before.hidden || shownIn != before.shown {
            if launch.script != nil {
                scriptInspectorHidden = hidden
                scriptInspectorShown = shownIn
            } else {
                UserDefaults.standard.set(hidden.sorted(), forKey: Self.inspectorHiddenKey)
                UserDefaults.standard.set(shownIn.sorted(), forKey: Self.inspectorShownKey)
            }
        }
        if apply { for w in windows.values { w.applyPanes() } }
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

/// The editors' link resolution over the core's index (cheap reads of the
/// last snapshot's view, on any thread).
struct CoreLinks: LinkResolver, @unchecked Sendable {
    let core: Core

    func noteExists(_ target: String) -> Bool {
        core.noteExists(target: target)
    }

    func resolveFile(_ target: String) -> URL? {
        core.resolveFile(target: target).map { URL(filePath: $0) }
    }
}
#endif
