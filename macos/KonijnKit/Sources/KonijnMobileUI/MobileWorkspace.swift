#if os(iOS)
// The iOS app's state: the vault, the open note, Back and Forward, the one
// editor, the plugins, and what the app's commands do — from the palette,
// the bar under the notes, the lists' menus, keyboard shortcuts and the
// iPad menu bar alike.

public import Foundation
public import Observation
public import KonijnCore
public import KonijnEditor
import KonijnPlugins
import KonijnDataview
import UIKit

@MainActor @Observable
public final class MobileWorkspace {
    public let vault = MobileVault()
    /// The open note.
    public var selection: URL? {
        didSet {
            // A folder is never the selection (the list opens it in place).
            if let selection, (try? selection.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                self.selection = oldValue
                return
            }
            if let selection, !navigating { history.record(selection) }
            // Open in the editor at once, so a plugin that opened a note
            // finds it there (the view comes on screen a moment later).
            if let selection, editor.url != selection { editor.open(selection) }
            plugins?.scheduleSync()
        }
    }
    @ObservationIgnored public let editor = MobileEditorController()
    /// The keyboard is up in the note.
    public internal(set) var editing = false

    public enum Sheet: String, Identifiable {
        case palette, quickOpen, customizeBar, pick, settings
        public var id: String { rawValue }
    }
    public var sheet: Sheet?
    /// The list's search is open.
    public var searching = false
    /// The bar under the notes (kept per device).
    public var bar = ActionBar.load() {
        didSet { bar.save() }
    }
    /// The settings on this device (Settings): the editor follows them.
    public var settings = Settings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            editor.settings = settings
            if settings.theme != oldValue.theme { applyTheme() }
        }
    }
    /// Bumped when the plugins' list or states change (Settings ▸ Plugins).
    var pluginsVersion = 0
    /// A note or folder being renamed from a list or the palette.
    public var renaming: URL?
    /// Commands run lately, most recent first (the palette shows them first).
    public private(set) var recent: [String] = []
    private(set) var history = NoteHistory()
    private var navigating = false
    /// The palette was opened from the note with the keyboard up: it offers
    /// the editor's commands too.
    private(set) var paletteFromEditor = false

    /// The vault's plugins (started when the first vault opens).
    @ObservationIgnored private(set) var plugins: PluginManager?
    @ObservationIgnored private var pluginBridge: MobilePluginBridge?
    /// The commands plugins registered, in order (the bar and the palette
    /// show them).
    var pluginCommands: [PluginCommand] = []
    /// Every command's shortcuts, resolved as on the Mac (`refreshKeyBindings`).
    var keyBindings: [KeyBinding] = []
    @ObservationIgnored var keymapPending = false
    /// A link that came before the vault was open (`openURL`).
    @ObservationIgnored var pendingURL: URL?
    /// A plugin's notice, shown over the notes for a while.
    /// The list's open folders.
    public var expandedFolders: Set<URL> = []
    public internal(set) var toast: String?
    @ObservationIgnored var toastTask: Task<Void, Never>?
    /// What a plugin is asking: a choice from a list (the `pick` sheet), a
    /// line of text, a yes or no.
    var picking: PickRequest?
    var prompting: PromptRequest?
    var confirming: ConfirmRequest?

    public init() {
        editor.settings = settings
        editor.onEditingChanged = { [weak self] in self?.editing = $0 }
        editor.onStateChanged = { [weak self] in self?.plugins?.scheduleSync() }
        editor.onSaved = { [weak self] in
            self?.plugins?.noteSaved()
            self?.plugins?.vaultChanged()
            DataviewService.shared.vaultChanged()
        }
        editor.onToggledElsewhere = { [weak self] in
            DataviewService.shared.vaultChanged()
            Task { await self?.vault.rescan() }
        }
        editor.onAppearanceChanged = { [weak self] in self?.plugins?.appearanceChanged() }
        editor.onKeyCommand = { [weak self] id in self?.plugins?.commandRan(id, source: .hotkey) }
        vault.onOpen = { [weak self] root in self?.vaultOpened(root) }
        vault.onRescan = { [weak self] in
            self?.plugins?.vaultChanged()
            DataviewService.shared.vaultChanged()
        }
    }

    // MARK: Notes

    public func open(_ url: URL) { selection = url }

    public var canGoBack: Bool { history.canStep(-1) }
    public var canGoForward: Bool { history.canStep(1) }
    public func goBack() { step(-1) }
    public func goForward() { step(1) }

    func step(_ d: Int) {
        guard let url = history.step(d) else { return }
        navigating = true
        selection = url
        navigating = false
    }

    /// Where a new note or folder goes: the open note's folder (Settings ▸
    /// New notes ▸ current), else the vault's root.
    func newItemFolder() -> URL? {
        guard let root = vault.vault?.root else { return nil }
        if settings.newNoteLocation == "current", let note = selection { return note.deletingLastPathComponent() }
        return root
    }

    /// A new note, open with the keyboard up.
    public func newNote(in folder: URL? = nil) {
        guard let dir = folder ?? newItemFolder(), let url = vault.createNote(in: dir) else { return }
        selection = url
        editor.focus()
    }

    /// A new folder, its name up for editing.
    public func newFolder(in folder: URL? = nil) {
        guard let dir = folder ?? newItemFolder(), let url = vault.createFolder(in: dir) else { return }
        renaming = url
    }

    /// Rename a note or folder (the open note, or one it is in, follows).
    public func rename(_ url: URL, to name: String) {
        guard name != url.deletingPathExtension().lastPathComponent else { return }
        if let open = selection, affects(url, open) { editor.saveNow() }
        guard let moved = vault.rename(url, to: name) else { return }
        followMove(from: url, to: moved)
    }

    /// A note or folder moved: Back and Forward follow, and the open note
    /// if it was the one or in it.
    func followMove(from url: URL, to moved: URL) {
        history.remap(from: url, to: moved)
        guard let open = selection, affects(url, open) else { return }
        let o = url.standardizedFileURL.path(percentEncoded: false)
        let p = open.standardizedFileURL.path(percentEncoded: false)
        let now = p == o ? moved : URL(filePath: moved.standardizedFileURL.path(percentEncoded: false) + p.dropFirst(o.count))
        editor.followMove(to: now)
        navigating = true
        selection = now
        navigating = false
    }

    /// Move a note or folder to the Trash; the open note, if it went, gives
    /// way to the one before it.
    public func trash(_ url: URL) {
        do {
            try moveToTrash(url)
        } catch {
            vault.notice = MobileVault.Notice(title: "Couldn’t Move to the Trash", message: error.localizedDescription)
        }
    }

    /// `trash`, failing with the error (plugins get it, `vault.trash`).
    func moveToTrash(_ url: URL) throws {
        let open = selection.map { affects(url, $0) } ?? false
        if open { editor.saveNow() }
        try vault.moveToTrash(url)
        history.remove(url)
        if open {
            if history.current == nil { editor.open(nil) }
            navigating = true
            selection = history.current
            navigating = false
        }
    }

    /// `url` is `note`, or a folder `note` is in.
    func affects(_ url: URL, _ note: URL) -> Bool {
        let u = url.standardizedFileURL.path(percentEncoded: false)
        let n = note.standardizedFileURL.path(percentEncoded: false)
        return n == u || n.hasPrefix(u.hasSuffix("/") ? u : u + "/")
    }

    // MARK: Palette

    public func showPalette() {
        paletteFromEditor = editing && selection != nil
        sheet = .palette
    }

    public func showQuickOpen() { sheet = .quickOpen }

    public struct PaletteCommand: Identifiable {
        public var id: String
        public var name: String
        public var category: String
        public var shortcut: String?
        public var icon: String?
        public var enabled = true
        var run: () -> Void
        public var title: String { "\(category): \(name)" }
    }

    func appCommand(_ id: String, enabled: Bool = true, _ run: @escaping () -> Void) -> PaletteCommand? {
        guard let s = AppCommands.spec(id) else { return nil }
        let key = s.defaults.first.flatMap { KeyStroke(parsing: $0)?.display }
        return PaletteCommand(id: id, name: s.name, category: s.category, shortcut: key, icon: s.icon, enabled: enabled, run: run)
    }

    /// The app's own commands, available now or not: the ones both
    /// platforms have, and iOS's (the sheets the ⋯ menu opens).
    func appPaletteCommands() -> [PaletteCommand] {
        let note = selection
        return [
            appCommand("file.new-note") { [weak self] in self?.newNote() },
            appCommand("file.new-folder") { [weak self] in self?.newFolder() },
            appCommand("file.open-note") { [weak self] in self?.showQuickOpen() },
            appCommand("file.rename", enabled: note != nil) { [weak self] in self?.renaming = note },
            appCommand("file.move-to-trash", enabled: note != nil) { [weak self] in if let note { self?.trash(note) } },
            appCommand("edit.find", enabled: note != nil) { [weak self] in self?.editor.showFind() },
            appCommand("go.back", enabled: canGoBack) { [weak self] in self?.goBack() },
            appCommand("go.forward", enabled: canGoForward) { [weak self] in self?.goForward() },
        ].compactMap { $0 } + [
            PaletteCommand(id: "app.settings", name: "Settings…", category: "App", icon: "gearshape") { [weak self] in
                self?.show(.settings)
            },
            PaletteCommand(id: "view.customize-toolbar", name: "Customize Toolbar…", category: "View", icon: "slider.horizontal.3") { [weak self] in
                self?.show(.customizeBar)
            },
            PaletteCommand(id: "file.other-vault", name: "Other Vault…", category: "File", icon: "folder") { [weak self] in
                self?.selection = nil
                self?.vault.close()
            },
        ]
    }

    /// The editor's commands, for the open note (the palette offers them
    /// when it was opened from the note; the bar, when a note shows).
    func editorPaletteCommands(withIcons: Bool) -> [PaletteCommand] {
        let inTable = selection != nil && editor.model.inTable
        return EditorCommands.all.filter { !$0.inTable || inTable }.map { c in
            PaletteCommand(id: c.id, name: c.name, category: c.category, shortcut: editor.shortcut(c.id),
                           icon: withIcons ? Self.editorIcons[c.id] ?? "textformat" : nil, enabled: selection != nil) { [weak self] in
                self?.editor.textView?.becomeFirstResponder()
                self?.editor.run(c.id)
            }
        }
    }

    /// The editor's commands as buttons.
    static let editorIcons: [String: String] = {
        var icons = [
            "edit.move-line-up": "arrow.up.to.line", "edit.move-line-down": "arrow.down.to.line",
            "edit.duplicate-line": "plus.square.on.square", "edit.delete-line": "delete.left",
            "format.bold": "bold", "format.italic": "italic", "format.strikethrough": "strikethrough",
            "format.highlight": "highlighter", "format.code": "chevron.left.forwardslash.chevron.right",
            "format.link": "link", "format.toggle-task": "checklist", "format.list": "list.bullet",
            "format.insert-table": "tablecells", "format.body": "text.alignleft",
            "table.add-row": "rectangle.split.1x2", "table.delete-row": "minus.rectangle",
            "table.add-column": "rectangle.split.2x1", "table.delete-column": "minus.rectangle",
        ]
        for n in 1...6 { icons["format.heading-\(n)"] = "\(n).square" }
        return icons
    }()

    /// What the palette offers now: the app's commands, the plugins', and
    /// the editor's when it was opened from the note.
    func paletteCommands() -> [PaletteCommand] {
        let note = selection
        var out = appPaletteCommands().filter(\.enabled)
        out += pluginCommands.filter { !$0.hidden }.map { pluginPaletteCommand($0, source: .palette) }.filter(\.enabled)
        if note != nil, paletteFromEditor { out += editorPaletteCommands(withIcons: false) }
        return out
    }

    // MARK: The bar under the notes

    /// Everything the bar can hold, available now or not: Search, and
    /// every command the palette has (the app's, the plugins', the
    /// editor's, which act on the note that shows). New notes and folders
    /// from here go in the vault's root.
    public func barActions() -> [PaletteCommand] {
        let root = vault.vault?.root
        let search = PaletteCommand(id: "list.search", name: "Search", category: "List", icon: "magnifyingglass") { [weak self] in
            self?.searching = true
        }
        let palette = appCommand("file.command-palette") { [weak self] in self?.showPalette() }
        let app = appPaletteCommands().map { c -> PaletteCommand in
            switch c.id {
            case "file.new-note": var n = c; n.run = { [weak self] in self?.newNote(in: root) }; return n
            case "file.new-folder": var n = c; n.run = { [weak self] in self?.newFolder(in: root) }; return n
            default: return c
            }
        }
        let plugins = pluginCommands.filter { !$0.hidden }.map { pluginPaletteCommand($0, source: .menu) }
        let builtins = ([palette].compactMap { $0 } + app + editorPaletteCommands(withIcons: true)).map { announced($0, .menu) }
        return [search] + builtins + plugins
    }

    /// What Shortcuts can run (Run Command): every command the palette
    /// has, whether it can run now or not.
    func intentCommands() -> [PaletteCommand] {
        let plugins = pluginCommands.filter { !$0.hidden }.map { pluginPaletteCommand($0, source: .api) }
        let builtins = appPaletteCommands() + [appCommand("file.command-palette") { [weak self] in self?.showPalette() }].compactMap { $0 }
            + editorPaletteCommands(withIcons: false)
        return builtins.map { announced($0, .api) } + plugins
    }

    func rankedCommands(_ query: String) -> [PaletteCommand] {
        rankCommands(paletteCommands(), query: query, recent: recent, id: \.id, name: \.name, title: \.title)
    }

    /// What to do once the sheet has gone.
    @ObservationIgnored private var afterSheet: (() -> Void)?

    /// Run a palette command once the palette has gone (what it does may
    /// show a sheet, an alert or the keyboard of its own).
    func run(_ c: PaletteCommand) {
        recent.removeAll { $0 == c.id }
        recent.insert(c.id, at: 0)
        if recent.count > 8 { recent.removeLast() }
        // Plugin commands announce themselves as they run.
        if !pluginCommands.contains(where: { $0.id == c.id }) { plugins?.commandRan(c.id, source: .palette) }
        afterSheet = c.run
        sheet = nil
    }

    /// Show `kind` once the sheet that is up has gone.
    /// Show `kind` now, or once the sheet that is up has gone.
    func show(_ kind: Sheet) {
        if sheet == nil { sheet = kind } else { replaceSheet(with: kind) }
    }

    func replaceSheet(with kind: Sheet) {
        let next = afterSheet
        afterSheet = { [weak self] in
            next?()
            self?.sheet = kind
        }
        sheet = nil
    }

    func setPlugins(_ manager: PluginManager, bridge: MobilePluginBridge) {
        plugins = manager
        pluginBridge = bridge
        manager.onChange = { [weak self] in self?.pluginsVersion += 1 }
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

    /// The sheet has gone (its onDismiss).
    func sheetDismissed() {
        // A plugin's list closed without a choice.
        if picking?.shown == true { answerPick(nil) }
        let next = afterSheet
        afterSheet = nil
        next?()
    }

    /// Notes for Quick Open and the list's search, best first.
    func searchNotes(_ query: String, limit: Int = 50) -> [NoteEntry] {
        vault.index?.search(query, limit: limit) ?? []
    }
}
#endif
