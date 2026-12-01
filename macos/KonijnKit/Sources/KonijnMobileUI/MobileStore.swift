#if os(iOS)
// The iOS app's one piece of state: the running Rust core and its latest
// snapshot, with the big parts fetched only when their version moves (as
// the Mac's AppStore does).
//
// Every decision is the core's: the store sends inputs, takes snapshots
// when the core says something changed, and makes the app follow — the
// note list (the core's sidebar tree), the open note (the active core
// window's, in the one editor: `NoteController`), the switcher (Quick
// Open, the palette, Daily Note…), the panes, notices, settings, and the
// one-shot requests a snapshot carries (rename, commands for the shell).
//
// One window. The core keeps windows with a note and a history each; on
// iOS the app shows one, the active one (a phone has room for one, and an
// iPad's split view shows one note beside the list). New tabs and windows
// are the Mac's (`missingCommands`); iPad multitasking with a scene per
// core window could come later.
//
// What iOS lacks: the Mac's window and app actions, and agents (they don't
// run on a phone: Ask Agent… and the skills aren't offered; panes agents
// wrote on the Mac are shown). The core is told at start.

public import Foundation
public import Observation
public import KonijnRust
import SwiftUI
import KonijnCore
import KonijnEditor
import UIKit

@MainActor @Observable
public final class MobileStore {
    public private(set) static var shared: MobileStore?

    @ObservationIgnored public let core: Core
    @ObservationIgnored private let host: MobileHost
    @ObservationIgnored let files: CoordinatedFiles
    @ObservationIgnored private let watcher: PresenterWatcher
    /// Which vault, and its folder's access.
    public let vaults = MobileVault()
    /// A `--script` run: the defaults, nothing saved over the user's.
    let scripted: Bool

    public private(set) var snapshot: Snapshot
    /// The vault's tree, as nested nodes for the list.
    private(set) var outline: [OutlineNode] = []
    /// The vault's folders, by path: a folder's screen finds its notes here.
    private(set) var foldersByPath: [String: OutlineNode] = [:]
    /// The folders the list has gone into, from the top (its navigation
    /// stack: back goes up one).
    var folderPath: [FolderRoute] = []
    /// The core's visible sidebar rows, by path (folders' expansion).
    private(set) var rows: [String: SidebarRow] = [:]
    /// Every command, in the core's order, and by id.
    private(set) var commands: [CommandItem] = []
    private(set) var commandsByID: [String: CommandItem] = [:]
    public private(set) var settings: SettingsSnapshot
    private(set) var notices: [NoticeItem] = []
    private(set) var switcherRows: [SwitcherRow] = []
    /// The vault's panes, by id (a window shows those its snapshot names).
    private(set) var panesByID: [UInt64: PaneItem] = [:]
    /// The editors' links: the core's index.
    @ObservationIgnored private(set) lazy var links = CoreLinks(core: core)
    /// The active window's note, in the one editor.
    @ObservationIgnored private(set) var note: NoteController!
    /// The Panes view's sections, by pane.
    @ObservationIgnored private(set) var sections: [UInt64: PaneSection] = [:]

    public enum Sheet: String, Identifiable {
        case settings, customizeBar
        public var id: String { rawValue }
    }
    public var sheet: Sheet?
    /// The bar under the notes, the user's own (kept per device; a
    /// scripted run has the defaults and keeps nothing).
    var bar: ActionBar {
        didSet { if !scripted { bar.save() } }
    }
    /// The bar's Search was tapped under a note (iPhone): the list's
    /// screen shows its search once it is back.
    var searchAsked = false
    /// The inspector: the panes and the note's Contents (beside the note on
    /// iPad, a sheet on iPhone).
    public var showingPanes = false
    /// The inspector's chosen tab (`keepPaneChoice`).
    private(set) var chosenTab: InspectorTab?
    /// Someone chose it (a tap, Add to Panes): else the first tab stays
    /// chosen as tabs come, panes before the note's own.
    @ObservationIgnored private var tabChosen = false
    /// The window's tabs when the choice was last kept (for the tab in the
    /// place of one that went).
    @ObservationIgnored private var paneOrder: [InspectorTab] = []
    /// The note's headings and properties, as Contents and Properties show
    /// them (from the editor's text).
    private(set) var noteHeadings: [NoteHeading] = []
    private(set) var noteProperties: [NoteProperty] = []
    /// Show Front Matter in Note (Properties' menu), for the note shown.
    private(set) var frontmatterShown = false
    @ObservationIgnored private var headingsScheduled = false
    /// Add to Panes asked for this pane: chosen and shown once the window has it.
    @ObservationIgnored private var pendingPane: UInt64?
    /// iPhone: the list or the note.
    var compactColumn: NavigationSplitViewColumn = .sidebar
    /// The keyboard is up in the note.
    public internal(set) var editing = false
    /// The focused block's path (the note, the blocks above it, it): what
    /// the bar over the note shows; empty: the whole note shows.
    public internal(set) var focusPath: [FocusCrumb] = []
    /// A name being asked for: the note's (Rename…) or a row's (a new folder).
    struct Renaming: Identifiable, Equatable {
        /// The window's note (Rename…), a row the core is naming (a new
        /// folder), a row's file (its menu).
        enum Target: Equatable { case note(window: UInt64), row(path: String), file(path: String) }
        var target: Target
        var name: String
        var id: String { "\(target)" }
    }
    var renaming: Renaming?
    /// The notice over the notes.
    private(set) var toast: NoticeItem?
    /// `--script` runs: the bare editor the editor scenarios type into.
    var scenarioEditor: MobileEditorController?

    @ObservationIgnored private var seen = Seen()
    @ObservationIgnored private var focus = Focus(area: .other, inTable: false)
    /// The user asked for a note (a tap, a command, a link): the iPhone
    /// shows it once it comes.
    @ObservationIgnored private var openAsked: Date?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var background: UIBackgroundTaskIdentifier = .invalid
    /// How many snapshots were taken.
    @ObservationIgnored private(set) var refreshes = 0

    private struct Seen {
        var tree: UInt64 = 0
        var rows: UInt64 = 0
        var commands: UInt64 = 0
        var settings: UInt64 = 0
        var notices: UInt64 = 0
        var switcherRows: UInt64 = 0
        var runRequest: UInt64 = 0
        var shellRequest: UInt64 = 0
        var index: UInt64 = 0
        var panes: UInt64 = 0
        var vaultRoot: String?
        var renames: [UInt64: UInt64] = [:]
        var paneRequests: [UInt64: UInt64] = [:]
        var noteID: UInt64?
        var theme: String?
        var noticesAnnounced: UInt64 = 0
    }

    /// The Mac's commands iOS has no way to carry out (the system does
    /// Undo, Cut, Copy, Paste and Select All itself), and what makes no
    /// sense here (tabs, windows, the app's own menu).
    static let missingCommands = [
        "app.about", "app.hide", "app.hide-others", "app.show-all", "app.quit", "help.", "window.",
        "file.new-tab", "file.close-tab", "file.close-window", "file.reveal-in-finder", "file.reveal-in-sidebar",
        "view.sidebar", "view.reading", "view.full-screen",
        "edit.undo", "edit.redo", "edit.cut", "edit.copy", "edit.paste", "edit.paste-plain", "edit.delete", "edit.select-all",
        "edit.find-next", "edit.find-previous", "edit.use-selection-for-find", "edit.jump-to-selection",
        "edit.upper-case", "edit.lower-case", "edit.capitalize", "edit.start-speaking", "edit.stop-speaking", "edit.emoji",
    ]

    static func lacks(_ id: String) -> Bool {
        missingCommands.contains { $0 == id || ($0.hasSuffix(".") && id.hasPrefix($0)) }
    }

    /// Starts the core (`Core.start` returns at once) and takes the first
    /// snapshot right away: the first `changed()` may come before.
    public init() {
        let scripted = CommandLine.arguments.contains("--script")
        self.scripted = scripted
        bar = scripted ? ActionBar() : ActionBar.load()
        host = MobileHost()
        files = CoordinatedFiles()
        watcher = PresenterWatcher(files: files)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Konijn", directoryHint: .isDirectory)
        let options = StartOptions(
            support: scripted ? .ephemeral : .at(path: support.path(percentEncoded: false)),
            vault: nil, note: nil, bridge: false, helper: nil, approvals: false,
            fileSystem: files, watcher: watcher, agents: false,
            missingCommands: Self.missingCommands, restoreVault: false)
        core = Core.start(host: host, options: options)
        snapshot = core.snapshot()
        settings = core.settings()
        note = NoteController(store: self)
        vaults.store = self
        Self.shared = self
        apply(snapshot, initial: true)
    }

    // MARK: - Input

    public func send(_ input: Input) {
        core.send(input: input)
    }

    /// The editors hand their text over (before anything that may show
    /// another note, and when the app leaves the foreground).
    public func flush() {
        note.flush()
        for s in sections.values { s.flush() }
    }

    /// Run a command by id: the core's in the core, the shell's here.
    @discardableResult
    public func run(_ id: String) -> Bool {
        guard let c = commandsByID[id], !Self.lacks(id) else { return false }
        switch c.owner {
        case .core:
            flush()
            openAsked = Date()
            send(.command(id: id))
            return true
        case .shell:
            return performShell(id)
        }
    }

    /// The shell's own commands, as iOS carries them out.
    @discardableResult
    func performShell(_ id: String) -> Bool {
        let editor = note.editor
        switch id {
        case "app.settings":
            sheet = .settings
        case "file.open-folder":
            vaults.choose()
        case "edit.find", "edit.find-replace":
            guard note.noteID != nil else { return false }
            editor.showFind(replace: id == "edit.find-replace")
        default:
            guard note.noteID != nil, EditorCommands.command(id) != nil else { return false }
            editor.focus()
            return editor.run(id)
        }
        return true
    }

    /// The bar's Search under a note (iPhone): back to the list, searching
    /// once the list has slid in.
    func askSearch() {
        compactColumn = .sidebar
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            searchAsked = true
        }
    }

    /// A note is about to open (a new note from a folder's menu): show it
    /// on the iPhone once it comes.
    func expectNote() {
        openAsked = Date()
    }

    /// Open the note at `path` (vault-relative) in the window: a tap in the
    /// list, a search result.
    func open(_ path: String) {
        guard let w = snapshot.activeWindow else { return }
        flush()
        openAsked = Date()
        if note.notePath == path { compactColumn = .detail }
        send(.window(window: w, input: .open(path: path, newWindow: false)))
    }

    /// Open the note at `path` with the caret at the start of `line`
    /// (1-based; a full-text search's result).
    func open(_ path: String, line: UInt32?) {
        guard let line else { return open(path) }
        flush()
        openAsked = Date()
        if note.notePath == path { compactColumn = .detail }
        var url = URLComponents()
        url.scheme = "konijn"
        url.host = "open"
        url.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "line", value: String(line))]
        if let s = url.url?.absoluteString { send(.openUrl(url: s)) }
    }

    /// The notes and folders in `folder` (vault-relative; "": the top), as
    /// the sidebar orders them: folders first.
    func children(of folder: String) -> [OutlineNode] {
        folder.isEmpty ? outline : foldersByPath[folder]?.children ?? []
    }

    /// A link in the note (or a pane): a note's in the window, `konijn://`
    /// to the core, the rest to the system.
    func openLink(_ link: LinkTarget.Kind) {
        switch link {
        case let .note(target):
            guard let w = snapshot.activeWindow else { return }
            flush()
            openAsked = Date()
            send(.window(window: w, input: .openLink(target: target, newWindow: false)))
        case let .url(s):
            if s.lowercased().hasPrefix("konijn:") {
                openURL(URL(string: s))
            } else if let u = URL(string: s) {
                UIApplication.shared.open(u)
            }
        }
    }

    /// A `konijn://` link (one that opened the app, or one tapped in a note).
    public func openURL(_ url: URL?) {
        guard let url, url.scheme?.lowercased() == "konijn" || url.scheme?.lowercased() == "larch" || url.scheme?.lowercased() == "safire" else { return }
        flush()
        openAsked = Date()
        send(.openUrl(url: url.absoluteString))
    }

    /// Hand the open note's text over, and once more after a while, and
    /// keep the app running until the core has written it (the system
    /// suspends an app soon after it leaves the screen).
    public func leavingForeground() {
        flush()
        guard background == .invalid else { return }
        background = UIApplication.shared.beginBackgroundTask(withName: "Saving notes") { [weak self] in self?.endBackground() }
        Task { [weak self] in
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.refresh()
                if !self.snapshot.windows.contains(where: { $0.note?.unsaved == true }) { break }
            }
            self?.endBackground()
        }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    /// Back on screen: the core checks the open notes and rescans (a
    /// suspended app isn't told of changes), and the cloud is asked again.
    public func becameActive() {
        guard snapshot.vault != nil else { return }
        send(.activated)
        vaults.fetchMissing()
    }

    /// Until the core has the vault at `root` open (its first scan), or the
    /// time is up.
    func waitForVault(_ root: String, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            refresh()
            if snapshot.vault?.root == root { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    // MARK: - Focus

    /// Where the keyboard is now, told to the core when it changes (the
    /// Editor-context commands and the palette depend on it).
    func updateFocus() {
        let f = editing ? Focus(area: .editor, inTable: note.editor.isViewLoaded && note.editor.model.inTable) : Focus(area: .other, inTable: false)
        guard f != focus else { return }
        focus = f
        send(.focus(focus: f))
    }

    // MARK: - Snapshots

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
        if initial || next.commandsVersion != seen.commands {
            seen.commands = next.commandsVersion
            commands = core.commands()
            commandsByID = Dictionary(commands.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            note.editor.takenKeys = Set(menuCommands.flatMap(\.keys))
        }
        let vaultMoved = next.vault?.root != seen.vaultRoot
        if initial || next.sidebar.treeVersion != seen.tree || vaultMoved {
            seen.tree = next.sidebar.treeVersion
            outline = OutlineNode.build(core.sidebarTree())
            var folders: [String: OutlineNode] = [:]
            func add(_ nodes: [OutlineNode]) {
                for n in nodes where n.folder {
                    folders[n.path] = n
                    add(n.children)
                }
            }
            add(outline)
            foldersByPath = folders
            // A folder gone (renamed, trashed, another vault): the list goes
            // back to the folder above it that is left.
            if vaultMoved {
                folderPath = []
            } else if let gone = folderPath.firstIndex(where: { folders[$0.path] == nil }) {
                folderPath.removeSubrange(gone...)
            }
        }
        seen.vaultRoot = next.vault?.root
        // Where the vault's `.trash` is.
        if vaultMoved { files.root = next.vault?.root }
        if !initial, next.indexVersion != seen.index {
            note.editor.restyleAll()
            for s in sections.values { s.editor.restyleAll() }
        }
        seen.index = next.indexVersion
        if initial || next.sidebar.rowsVersion != seen.rows {
            seen.rows = next.sidebar.rowsVersion
            let list = core.sidebarRows(start: 0, count: next.sidebar.rowCount)
            rows = Dictionary(list.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            if let r = list.first(where: \.renaming), renaming?.target != .row(path: r.path) {
                renaming = Renaming(target: .row(path: r.path), name: r.name)
            }
        }
        if initial || next.noticesVersion != seen.notices {
            seen.notices = next.noticesVersion
            notices = core.notices()
            applyNotices()
        }
        if initial || next.panesVersion != seen.panes {
            seen.panes = next.panesVersion
            let list = next.paneCount == 0 ? [] : core.panes()
            panesByID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            syncSections()
        }
        // The window's panes follow its note (its folders') as well.
        keepPaneChoice()
        if let s = next.switcher, s.rowsVersion != seen.switcherRows || old.switcher?.kind != s.kind || old.switcher == nil {
            seen.switcherRows = s.rowsVersion
            switcherRows = core.switcherRows(start: 0, count: min(s.rowCount, 500))
        }
        if initial {
            seen.runRequest = next.runRequest?.serial ?? 0
        }
        guard next.ready else { return }
        let window = activeWindow
        note.apply(window)
        noteShown(window, vaultMoved: vaultMoved)
        if let w = window {
            // Add to Panes: its pane shows, chosen (once the window has it).
            let asked = seen.paneRequests[w.id] ?? w.paneRequests
            seen.paneRequests[w.id] = w.paneRequests
            if w.paneRequests > asked { pendingPane = w.paneRequest }
            if let id = pendingPane, windowPanes.contains(where: { $0.id == id }) {
                pendingPane = nil
                choose(.pane(id))
                showingPanes = true
            }
            let last = seen.renames[w.id] ?? w.renameRequests
            seen.renames[w.id] = w.renameRequests
            if w.renameRequests > last, let n = w.note {
                // A new note (it came with the request): typing, the name
                // stays Untitled until the title is edited. Rename…: ask.
                if n.id != seen.noteID {
                    note.editor.focus()
                } else {
                    renaming = Renaming(target: .note(window: w.id), name: n.title)
                }
            }
        }
        seen.noteID = window?.note?.id
        if let r = next.runRequest, r.serial != seen.runRequest {
            seen.runRequest = r.serial
            let ran = runRequest(r.command)
            send(.shellAnswered(serial: r.serial, error: ran ? nil : "Konijn couldn’t run it here", editor: nil))
        }
        // iOS has no agents' bridge: nothing asks this; said so if it did.
        if let r = next.shellRequest, r.serial != seen.shellRequest {
            seen.shellRequest = r.serial
            send(.shellAnswered(serial: r.serial, error: "Konijn on iOS doesn’t do that", editor: nil))
        }
    }

    /// The active window (the one the app shows).
    var activeWindow: WindowSnapshot? {
        snapshot.activeWindow.flatMap { id in snapshot.windows.first { $0.id == id } } ?? snapshot.windows.first
    }

    /// A note came on: the iPhone shows it if the user asked for one.
    private func noteShown(_ w: WindowSnapshot?, vaultMoved: Bool) {
        let id = w?.note?.id
        guard id != seen.noteID else { return }
        if let asked = openAsked, Date().timeIntervalSince(asked) < 5, id != nil, !vaultMoved {
            compactColumn = .detail
            openAsked = nil
        }
        if id == nil, seen.noteID != nil { compactColumn = .sidebar }
    }

    // MARK: - Commands the core asks the shell to run

    /// Runs a command the core asks for; whether it ran.
    @discardableResult
    private func runRequest(_ id: String) -> Bool {
        guard let c = commandsByID[id] else { return false }
        if c.owner == .shell {
            return performShell(id)
        }
        // A core command on the editor's text and selection.
        if !note.runInEditor(id) {
            host.beep()
            return false
        }
        return true
    }

    /// The core's commands the iPad's menu bar has (the editor's own are
    /// its key commands, which iPadOS lists while ⌘ is held).
    var menuCommands: [CommandItem] {
        commands.filter { $0.owner == .core && $0.menu != nil && !Self.lacks($0.id) }
    }

    // MARK: - Settings

    private func settingsChanged() {
        if seen.theme != settings.theme {
            seen.theme = settings.theme
            applyTheme()
        }
        let s = editorSettings
        note.editor.settings = s
        for section in sections.values { section.editor.settings = s }
    }

    /// Settings ▸ Theme on every window of the app (the system's, unless
    /// light or dark is chosen).
    public func applyTheme() {
        let style: UIUserInterfaceStyle = switch settings.theme {
        case "light": .light
        case "dark": .dark
        default: .unspecified
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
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
        return s
    }

    public func edit(_ e: SettingsEdit) {
        send(.settings(edit: e))
    }

    // MARK: - Notices

    /// The newest notice shows over the notes while the core keeps it (its
    /// timeout); VoiceOver reads each as it comes.
    private func applyNotices() {
        for n in notices where n.id > seen.noticesAnnounced {
            seen.noticesAnnounced = n.id
            UIAccessibility.post(notification: .announcement, argument: n.text)
        }
        let next = notices.last
        guard next != toast else { return }
        toastTask?.cancel()
        if next == nil, toast != nil {
            // At least a moment on screen, so a quick one is seen.
            toastTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard !Task.isCancelled else { return }
                self?.toast = nil
            }
        } else {
            toast = next
        }
    }

    func dismissToast() {
        if let t = toast { send(.dismissNotice(id: t.id)) }
        toast = nil
    }

    // MARK: - Panes

    /// The panes the active window shows, in its order.
    var windowPanes: [PaneItem] {
        (activeWindow?.panes ?? []).compactMap { panesByID[$0] }
    }

    /// The section of each pane there is, made, updated or gone.
    private func syncSections() {
        for (id, s) in sections where panesByID[id] == nil {
            s.flush()
            sections[id] = nil
        }
        for (id, item) in panesByID {
            let s = sections[id] ?? {
                let s = PaneSection(store: self, item: item)
                sections[id] = s
                return s
            }()
            s.apply(item)
        }
        if windowTabs.isEmpty { showingPanes = false }
    }

    func section(_ id: UInt64) -> PaneSection? { sections[id] }

    /// The inspector's tabs in the active window: its panes, then Contents
    /// while it has a note.
    var windowTabs: [InspectorTab] {
        windowPanes.map { .pane($0.id) } + (activeWindow?.note != nil ? [.contents, .properties] : [])
    }

    /// The tab the inspector shows: the chosen one, else the first.
    var shownTab: InspectorTab? {
        let tabs = windowTabs
        return tabs.first { $0 == chosenTab } ?? tabs.first
    }

    /// The pane the inspector shows, when its tab is a pane's.
    var shownPane: PaneItem? {
        guard case let .pane(id)? = shownTab else { return nil }
        return panesByID[id]
    }

    /// Tab `tab` chosen; the one before hands its typing over.
    func choose(_ tab: InspectorTab) {
        tabChosen = true
        guard tab != chosenTab else { return }
        if case let .pane(old)? = chosenTab { sections[old]?.flush() }
        chosenTab = tab
        paneOrder = windowTabs
    }

    func choosePane(_ id: UInt64) { choose(.pane(id)) }

    /// The chosen tab while the window has it; gone (or none yet), the tab
    /// in its place, else the first.
    private func keepPaneChoice() {
        let tabs = windowTabs
        defer { paneOrder = tabs }
        guard !tabs.isEmpty else { return }
        if !tabChosen {
            if chosenTab != tabs[0] { chosenTab = tabs[0] }
            return
        }
        if let c = chosenTab, tabs.contains(c) { return }
        let at = chosenTab.flatMap { paneOrder.firstIndex(of: $0) } ?? 0
        let next = tabs[min(at, tabs.count - 1)]
        if chosenTab != next { chosenTab = next }
    }

    // MARK: - Contents

    /// The note's text changed (typed, another note): Contents follows,
    /// once the editor has parsed it.
    func noteTextChanged() {
        guard !headingsScheduled else { return }
        headingsScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.headingsScheduled = false
                let editor = self.note.editor
                let text = editor.session.storage.string as NSString
                let next = NoteContents.headings(editor.session.doc, text: text)
                if next != self.noteHeadings { self.noteHeadings = next }
                let props = NoteProperties.read(editor.session.doc, text: text)
                if props != self.noteProperties { self.noteProperties = props }
                if editor.showsFrontmatter != self.frontmatterShown { self.frontmatterShown = editor.showsFrontmatter }
            }
        }
    }

    // MARK: - Properties

    /// A property's field says `value` now: the note's front matter follows.
    func setProperty(_ p: NoteProperty, _ value: String) {
        let e = note.editor
        guard let next = NoteProperties.setting(e.noteText, p, to: value) else { return }
        e.applyPropertyEdit(next)
    }

    func addProperty(_ name: String) {
        let e = note.editor
        guard let next = NoteProperties.adding(e.noteText, key: name, to: noteProperties) else { return }
        e.applyPropertyEdit(next)
    }

    func removeProperty(_ p: NoteProperty) {
        let e = note.editor
        guard let next = NoteProperties.removing(e.noteText, key: p.key) else { return }
        e.applyPropertyEdit(next)
    }

    /// Show Front Matter in Note, flipped.
    func toggleFrontmatter() {
        note.editor.showsFrontmatter.toggle()
        frontmatterShown = note.editor.showsFrontmatter
    }

    /// A heading chosen in Contents: the note goes there (on iPhone the
    /// sheet goes first).
    func showHeading(_ line: Int) {
        if UIDevice.current.userInterfaceIdiom == .phone {
            showingPanes = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                MainActor.assumeIsolated { self?.note.editor.showHeading(line: line) }
            }
        } else {
            note.editor.showHeading(line: line)
        }
    }

    /// The pane next to `id`: Move Left / Move Right.
    func paneNeighbour(of id: UInt64, after: Bool) -> PaneItem? {
        let panes = windowPanes
        guard let i = panes.firstIndex(where: { $0.id == id }) else { return nil }
        let j = after ? i + 1 : i - 1
        return panes.indices.contains(j) ? panes[j] : nil
    }

    // MARK: - The Files app

    /// The Files app at `folder`.
    static func showInFiles(_ folder: URL) {
        if let url = URL(string: "shareddocuments://" + folder.path(percentEncoded: true)) { UIApplication.shared.open(url) }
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

/// A folder or note of the list, nested (the core's tree is depth first).
struct OutlineNode: Identifiable, Equatable {
    let path: String
    let name: String
    let folder: Bool
    let children: [OutlineNode]
    var id: String { path }

    static func build(_ nodes: [TreeNode]) -> [OutlineNode] {
        var i = 0
        func level(until end: Int) -> [OutlineNode] {
            var out: [OutlineNode] = []
            while i < end, i < nodes.count {
                let n = nodes[i]
                i += 1
                let below = min(i + Int(n.descendants), nodes.count)
                out.append(OutlineNode(path: n.path, name: n.name, folder: n.folder, children: level(until: below)))
            }
            return out
        }
        return level(until: nodes.count)
    }
}

/// One step of the focused block's path: its item's line (nil: the note).
public struct FocusCrumb: Hashable, Sendable {
    public var line: Int?
    public var title: String
}
#endif
