// The app's state: the running Rust core and its last snapshot. The core
// decides (what is open, what is saved, merged, renamed); the store sends it
// inputs and tells the views which part of the state moved.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneCore
import SunderstoneFiles
import SunderstoneRust
import UIKit

@MainActor protocol StoreObserver: AnyObject {
    func storeChanged(_ what: Store.Change)
}

@MainActor final class Store {
    struct Change: OptionSet {
        let rawValue: Int
        /// The folder (another one, or none).
        static let vault = Change(rawValue: 1)
        /// Its folders and notes, their dates and texts.
        static let files = Change(rawValue: 2)
        /// What is open, and in which tab.
        static let window = Change(rawValue: 4)
        static let settings = Change(rawValue: 8)
        static let notices = Change(rawValue: 16)
        /// The colours, the fonts, the size of the text.
        static let look = Change(rawValue: 32)
        /// Which folder or tag the list shows, and how.
        static let list = Change(rawValue: 64)
    }

    static private(set) var shared: Store!

    let core: Core
    let vault = Vault()
    let prefs = Preferences()
    private(set) var snapshot: Snapshot
    private(set) var settings: SettingsSnapshot
    private(set) var tree: [Folder] = []
    private(set) var notices: [NoticeItem] = []
    private(set) var style = EditorStyle()
    private(set) lazy var themes = ThemeFile(self)
    private(set) lazy var incoming = Incoming(self)
    private(set) lazy var locks = Locks(self)
    private let host = AppHost()
    private let observers = NSHashTable<AnyObject>.weakObjects()
    private var seenTree: UInt64 = 0
    private var background: UIBackgroundTaskIdentifier = .invalid
    /// Takes the text of the editor before another note may be shown.
    var flush: () -> Void = {}
    /// Asked of the screen: focus the name, go to a place, run a command.
    var onRename: () -> Void = {}
    var goal: Goal?
    /// The note the goal is in: another may still be on screen.
    var goalPath: String?
    var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// Where in a note to go once it's shown.
    enum Goal: Equatable { case line(Int), heading(String), start }

    /// `support`: where the core keeps its settings and state.
    init(support: URL, scripted: Bool = false) {
        var options = StartOptions(
            support: scripted ? .ephemeral : .at(path: support.path(percentEncoded: false)), vault: nil, note: nil, bridge: false, helper: nil, approvals: false)
        #if targetEnvironment(macCatalyst)
            options.fileSystem = MacFiles()
            options.watcher = EventsWatcher()
        #else
            let files = CoordinatedFiles()
            vault.files = files
            options.fileSystem = files
            options.watcher = PresenterWatcher(files: files)
        #endif
        options.agents = false
        options.missingCommands = ["app.", "help.", "agent."]
        options.restoreVault = false
        options.newNote = tr("Без названия")
        options.newFolder = tr("Новая папка")
        core = Core.start(host: host, options: options)
        snapshot = core.snapshot()
        settings = core.settings()
        Store.shared = self
        vault.store = self
        makeStyle()
        apply(snapshot, initial: true)
        setUpFiles()
        watchTheScreen()
    }

    func observe(_ o: any StoreObserver) { observers.add(o) }

    func tell(_ what: Change) {
        guard !what.isEmpty else { return }
        for case let o as any StoreObserver in observers.allObjects { o.storeChanged(what) }
    }

    func send(_ input: Input) { core.send(input: input) }

    // MARK: What is open

    var root: String? { snapshot.vault?.root }
    var window: WindowSnapshot? { snapshot.activeWindow.flatMap { id in snapshot.windows.first { $0.id == id } } ?? snapshot.windows.first }
    /// None while a file is over it.
    var note: NoteSnapshot? { file == nil ? window?.note : nil }
    var tabs: [WindowSnapshot] { snapshot.windows }

    /// The base or another file shown in place of the note, on the Mac.
    private(set) var file: String?
    /// The page or the view its link asked for.
    private(set) var filePart: String?
    /// The base a note was opened from: Back returns to it.
    private var cameFrom: (base: String, note: String)?
    /// Back brought it: the next one goes past it.
    private var cameBack = false
    /// The bases of the folder.
    private(set) var bases: [String] = []

    nonisolated static func isBase(_ path: String) -> Bool { path.lowercased().hasSuffix(".base") }
    nonisolated static func isNote(_ path: String) -> Bool { path.lowercased().hasSuffix(".md") }

    /// A file of the folder that is neither a note nor a base, and that no
    /// note shows: a picture in a note is seen there.
    struct Loose: Equatable, Sendable {
        var row: NoteRow
        /// What it is: `PDF · 1,2 МБ`.
        var about: String
    }
    private(set) var loose: [Loose] = []
    private var looking: Task<Void, Never>?

    private func findLoose() {
        looking?.cancel()
        guard let root else { return loose = [] }
        let core = core, locale = Language.locale
        looking = Task { [weak self] in
            // Changes come in bursts while notes are read and saved.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .utility) { core.looseFiles()?.filter { !Self.isBase($0) }.map { Self.about($0, in: root, locale) } }.value
            guard let self, !Task.isCancelled, let found, self.root == root, found != loose else { return }
            loose = found
            tell(.files)
        }
    }

    private nonisolated static func about(_ path: String, in root: String, _ locale: Locale) -> Loose {
        let a = try? FileManager.default.attributesOfItem(atPath: root + "/" + path)
        func ms(_ k: FileAttributeKey) -> Int64? { (a?[k] as? Date).map { Int64($0.timeIntervalSince1970 * 1000) } }
        let name = (path as NSString).lastPathComponent as NSString
        let size = (a?[.size] as? Int64)?.formatted(.byteCount(style: .file).locale(locale))
        return Loose(
            row: NoteRow(path: path, name: name.deletingPathExtension, folder: (path as NSString).deletingLastPathComponent, modifiedMs: ms(.modificationDate), createdMs: ms(.creationDate), private: nil),
            about: [name.pathExtension.uppercased(), size ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    func openFile(_ path: String, part: String? = nil, back: Bool = false) {
        flush()
        if isPhone { return Commands.main?.showFile(path, part: part) ?? () }
        guard file != path || part != nil else { return }
        file = path
        filePart = part
        cameBack = back
        tell(.window)
        filePart = nil
    }

    func closeFile() {
        guard file != nil else { return }
        file = nil
        tell(.window)
    }

    /// A note of the base shown.
    func openFromBase(_ path: String, newTab: Bool) {
        let from = file
        open(path, newTab: newTab)
        if let from, !newTab { cameFrom = (from, path) }
    }

    var canGoBack: Bool { file != nil ? !cameBack || window?.canGoBack == true : isFromBase || window?.canGoBack == true }
    private var isFromBase: Bool { cameFrom != nil && cameFrom?.note == window?.note?.path }

    func goBack() {
        if file != nil {
            if cameBack { command("go.back") }
            return closeFile()
        }
        if isFromBase, let b = cameFrom?.base {
            cameFrom = nil
            return openFile(b, back: true)
        }
        command("go.back")
    }

    func open(_ path: String, newTab: Bool = false, at goal: Goal? = nil) {
        if !Self.isNote(path), let root { return openFile(at: URL(filePath: root).appending(path: path)) }
        flush()
        let over = file != nil
        file = nil
        defer { if over { tell(.window) } }
        self.goal = goal
        goalPath = path
        guard let w = window else { return }
        send(.window(window: w.id, input: .open(path: path, newWindow: newTab)))
        // The same note, another place in it.
        if note?.path == path, !newTab, goal != nil { tell(.window) }
    }

    func openLink(_ target: String, newTab: Bool = false) {
        guard let w = window else { return }
        flush()
        let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        goal = parts.count > 1 ? .heading(String(parts[1])) : nil
        goalPath = parts[0].isEmpty ? note?.path : core.notePath(String(parts[0]))
        // `[[#Heading]]` is of this note.
        if parts[0].isEmpty { return tell(.window) }
        let name = String(parts[0])
        if core.resolveNote(target: name) == nil, let file = core.resolveFile(target: name) {
            goal = nil
            return openFile(at: URL(filePath: file), part: parts.count > 1 ? String(parts[1]) : nil)
        }
        if let note, core.notePath(name) == note.path { return tell(.window) }
        send(.window(window: w.id, input: .openLink(target: name, newWindow: newTab)))
    }

    func select(tab id: UInt64) {
        guard id != window?.id else { return closeFile() }
        flush()
        send(.window(window: id, input: .focused))
    }

    func close(tab id: UInt64) {
        flush()
        send(.window(window: id, input: .closed))
    }

    func step(tab by: Int) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0.id == window?.id }) else { return }
        select(tab: tabs[(i + by + tabs.count) % tabs.count].id)
    }

    func command(_ id: String) {
        flush()
        send(.command(id: id))
    }

    func files(_ input: FileInput) {
        flush()
        send(.files(input: input))
    }

    // MARK: Snapshots

    func refresh() {
        let next = core.snapshot()
        guard next != snapshot else { return }
        apply(next, initial: false)
    }

    private func apply(_ next: Snapshot, initial: Bool) {
        let old = snapshot
        snapshot = next
        var what: Change = []
        if initial || next.vault != old.vault { what.insert(.vault) }
        if initial || next.settingsVersion != old.settingsVersion {
            settings = core.settings()
            what.insert(.settings)
            if makeStyle() { what.insert(.look) }
        }
        if initial || next.sidebar.treeVersion != seenTree || what.contains(.vault) {
            seenTree = next.sidebar.treeVersion
            tree = Folder.tree(core.sidebarTree())
            what.insert(.files)
        }
        if next.indexVersion != old.indexVersion || next.searchVersion != old.searchVersion { what.insert(.files) }
        if initial || next.indexVersion != old.indexVersion || what.contains(.vault) { bases = next.vault == nil ? [] : core.filesWith(extension: "base") }
        if what.contains(.vault) { loose = [] }
        if initial || next.indexVersion != old.indexVersion || next.searchVersion != old.searchVersion || what.contains(.vault) { findLoose() }
        // Whatever opened a note, it's to be seen.
        let was = old.windows.first { $0.id == old.activeWindow }?.note?.id, now = next.windows.first { $0.id == next.activeWindow }?.note?.id
        if file != nil, was != now || what.contains(.vault) {
            file = nil
            what.insert(.window)
        }
        if initial || next.noticesVersion != old.noticesVersion {
            notices = core.notices()
            what.insert(.notices)
        }
        if initial || next.windows != old.windows || next.activeWindow != old.activeWindow { what.insert(.window) }
        if what.contains(.vault), !initial {
            vault.moved()
            themes.moved()
        }
        tell(what)
        for w in next.windows {
            let before = old.windows.first { $0.id == w.id }
            if w.id == next.activeWindow, w.renameRequests > (before?.renameRequests ?? 0), !initial, before != nil || w.renameRequests > 0 { onRename() }
        }
        if let r = next.runRequest, r != old.runRequest { send(.shellAnswered(serial: r.serial, error: tr("Команда недоступна"), editor: nil)) }
        if let r = next.shellRequest, r != old.shellRequest { send(.shellAnswered(serial: r.serial, error: tr("Команда недоступна"), editor: nil)) }
    }

    /// Until the core has the folder open, or the time is up.
    func wait(for root: String, seconds: Double = 30) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            refresh()
            if snapshot.vault?.root == root { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return false
    }

    // MARK: The look

    @discardableResult
    private func makeStyle() -> Bool {
        let theme = themes.theme ?? prefs.theme, zoom = min(max(settings.textScale, 0.5), 2), linked = prefs.linksSizes && Kit.canLink
        guard theme != style.theme || zoom != madeZoom || linked != madeLinked else { return false }
        (madeZoom, madeLinked) = (zoom, linked)
        let scale = style.scale
        style = EditorStyle(theme: theme, zoom: zoom, phone: isPhone, linked: linked)
        if style.scale != scale { NotificationCenter.default.post(name: Kit.resized, object: nil) }
        return true
    }
    private var madeZoom = 0.0, madeLinked = false

    /// The theme, or what is made of it, is another.
    func themeMoved() { if makeStyle() { tell(.look) } }

    /// Light, dark or as the system has it.
    var look: UIUserInterfaceStyle {
        switch ProcessInfo.processInfo.environment["SUNDERSTONE_LOOK"] ?? settings.theme {
        case "light": .light
        case "dark": .dark
        default: .unspecified
        }
    }

    func edit(_ e: SettingsEdit) { send(.settings(edit: e)) }

    // MARK: Coming and going

    /// The text goes to the core, and the app runs until it's on the disk.
    func leave() {
        flush()
        prefs.save()
        guard background == .invalid, tabs.contains(where: { $0.note != nil }) else { return }
        background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.rest() }
        Task {
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(100))
                refresh()
                if !tabs.contains(where: { $0.note?.unsaved == true }) { break }
            }
            rest()
        }
    }

    private func rest() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    func comeBack() {
        guard root != nil else { return }
        send(.activated)
        themes.look()
        vault.fetch()
        incoming.take()
    }

    /// Everything is written when this returns.
    func quit() {
        flush()
        prefs.save()
        core.shutdown()
    }
}

extension Core {
    /// The note a link names, by its path in the folder.
    func notePath(_ target: String) -> String? {
        guard let abs = resolveNote(target: target), let root = snapshot().vault?.root, abs.hasPrefix(root + "/") else { return nil }
        return String(abs.dropFirst(root.count + 1))
    }
}

/// A folder of the notes, with how many notes are in it and below.
struct Folder: Hashable, Identifiable {
    var path: String
    var name: String
    var depth: Int
    var count: Int
    var children: [Folder]
    var id: String { path }

    static func tree(_ nodes: [TreeNode]) -> [Folder] {
        var i = 0
        func level(_ end: Int) -> ([Folder], Int) {
            var out: [Folder] = [], notes = 0
            while i < end {
                let n = nodes[i]
                i += 1
                guard n.folder else {
                    notes += 1
                    continue
                }
                let (below, count) = level(min(i + Int(n.descendants), nodes.count))
                notes += count
                out.append(Folder(path: n.path, name: n.name, depth: Int(n.depth), count: count, children: below))
            }
            return (out, notes)
        }
        return level(nodes.count).0
    }

    static func find(_ path: String, in tree: [Folder]) -> Folder? {
        for f in tree {
            if f.path == path { return f }
            if path.hasPrefix(f.path + "/") { return find(path, in: f.children) }
        }
        return nil
    }
}

/// What the runtime asks of the app. It calls on its own thread; a burst of
/// changes gives one snapshot.
final class AppHost: SunderstoneRust.Host, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = false

    func changed() {
        let first = lock.withLock {
            defer { waiting = true }
            return !waiting
        }
        guard first else { return }
        main {
            self.lock.withLock { self.waiting = false }
            Store.shared?.refresh()
        }
    }

    private func main(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    func openUrl(url: String) { main { if let u = URL(string: url) { UIApplication.shared.open(u) } } }
    func reveal(path: String) { main { Files.reveal(URL(filePath: path)) } }
    func writeClipboard(text: String) { main { UIPasteboard.general.string = text } }
    func beep() {}
    func quit() {}
}

/// Files and folders in the system's own apps.
@MainActor enum Files {
    static func open(_ url: URL) {
        #if targetEnvironment(macCatalyst)
            UIApplication.shared.open(url)
        #else
            Preview.show(url)
        #endif
    }

    /// Finder with the item selected; the Files app at its folder.
    static func reveal(_ url: URL) {
        #if targetEnvironment(macCatalyst)
            if let kind = NSClassFromString("NSWorkspace") as? NSObject.Type, let shared = kind.value(forKey: "sharedWorkspace") as? NSObject {
                shared.perform(NSSelectorFromString("activateFileViewerSelectingURLs:"), with: [url] as NSArray)
            }
        #else
            if let u = URL(string: "shareddocuments://" + url.deletingLastPathComponent().path(percentEncoded: true)) { UIApplication.shared.open(u) }
        #endif
    }
}
