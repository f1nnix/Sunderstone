#if os(macOS)
// App-wide state and the glue between the window, settings, the sync and
// plugins.

public import AppKit
public import KonijnCore
import KonijnEditor
public import KonijnSync
import KonijnDataview
public import KonijnPlugins
import KonijnMarkdown

@MainActor
public final class AppServices {
    public static let shared = AppServices()

    public var settings = Settings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            applySettings(old: oldValue)
        }
    }

    public weak var main: MainWindowController?

    /// Tasks ↔ Reminders. Scripted runs never touch Reminders.
    public private(set) var sync: SyncEngine!
    public private(set) var syncState = SyncState()
    public var onSyncState: [(SyncState) -> Void] = []
    /// The vault's tasks (the planner refreshes it; links find tasks in it).
    public var taskIndex = TaskIndex()

    /// Plugins (started once the main window exists).
    public private(set) var plugins: PluginManager?
    var pluginBridge: PluginBridge?
    var appearanceObservation: NSKeyValueObservation?
    var menuActionObserver: (any NSObjectProtocol)?

    /// Start plugins: commands into the registry, events out to them.
    func startPlugins(main: MainWindowController) {
        let bridge = PluginBridge(main: main)
        pluginBridge = bridge
        let manager = PluginManager(app: bridge)
        plugins = manager
        let registry = CommandRegistry.shared
        registry.runPlugin = { id, source in
            _ = manager.runPluginCommand(id, source: PluginCommandSource(rawValue: source.rawValue) ?? .api)
        }
        registry.whenHolds = { when in manager.whenHolds(PluginWhen(rawValue: when.rawValue) ?? .always) }
        registry.onRun = { id, source in manager.commandRan(id, source: PluginCommandSource(rawValue: source.rawValue) ?? .api) }
        let menus = registry.onChange
        registry.onChange = { menus?(); manager.keymapChanged() }
        onVaultChanged.append { manager.vaultChanged() }
        onNoteSaved.append { _ in manager.noteSaved() }
        onWindowFocused.append { manager.windowFocused() }
        URLRouter.shared.pluginHandler = { url in manager.openURL(url) }
        // Built-in commands run from the menu bar (a click or the item's key
        // equivalent) don't go through the registry: announce them here.
        menuActionObserver = NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
            guard let item = note.userInfo?["MenuItem"] as? NSMenuItem, let id = item.representedObject as? String else { return }
            MainActor.assumeIsolated {
                guard registry.hasMenuItem(id), let c = registry.command(id), !c.isPlugin else { return }
                let source: PluginCommandSource = NSApp.currentEvent?.type == .keyDown ? .hotkey : .menu
                manager.commandRan(id, source: source)
            }
        }
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { _, _ in
            MainActor.assumeIsolated { manager.appearanceChanged() }
        }
    }

    /// Something plugins can see changed (the note, the selection, the
    /// planner, the sidebar): sent to them coalesced.
    public func pluginsStateChanged() {
        plugins?.scheduleSync()
    }

    /// Start the sync (at launch, after the ephemeral flag is known).
    public func startSync() {
        sync = SyncEngine(disabled: SupportFolder.ephemeral) { [weak self] state in
            guard let self else { return }
            self.syncState = state
            for f in self.onSyncState { f(state) }
        }
        onVaultChanged.append { [weak self] in self?.sync.poke() }
        onVaultChanged.append { DataviewService.shared.vaultChanged() }
        onNoteSaved.append { _ in DataviewService.shared.vaultChanged() }
        onNoteSaved.append { [weak self] _ in self?.sync.poke() }
        onWindowFocused.append { [weak self] in self?.sync.poke() }
    }

    /// Tell the sync which vault is open and whether it is on.
    public func configureSync() {
        sync?.configure(vault: main?.vault?.root, enabled: settings.remindersSync)
    }

    /// `konijn://task/<id>`: the task's note, caret on its line.
    public func showTask(blockID: String) {
        guard let main, let root = main.vault?.root else { return }
        func find() -> TaskItem? { taskIndex.task(withBlockID: blockID) }
        if find() == nil, let notes = main.index?.notes.map(\.url) {
            _ = taskIndex.refresh(notes)
        }
        guard let item = find() else { return }
        _ = root
        main.content.showPlanner(false)
        main.open(item.url)
        main.editor.revealLine(item.line)
    }
    /// Hooks for the sync, plugins and Dataview.
    public var onVaultChanged: [() -> Void] = []
    public var onNoteSaved: [(URL?) -> Void] = []
    public var onNoteOpened: [(URL) -> Void] = []
    public var onWindowFocused: [() -> Void] = []
    public var onSettingsChanged: [(Settings, Settings) -> Void] = []

    init() {
        settings.textScale = min(max(settings.textScale, 0.5), 2)
    }

    func applySettings(old: Settings) {
        if settings.theme != old.theme { applyTheme() }
        if settings.remindersSync != old.remindersSync { configureSync() }
        main?.setEditorSettings(settings)
        if settings.attachmentsFolder != old.attachmentsFolder || settings.attachmentLocation != old.attachmentLocation,
           let idx = main?.index { main?.install(idx) }
        for f in onSettingsChanged { f(settings, old) }
    }

    public func applyTheme() {
        switch settings.theme {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    public func setTextScale(_ s: Double) {
        settings.textScale = s
    }

    public func refreshMenus() {
        NSApp.mainMenu = MainMenu.build(registry: CommandRegistry.shared)
    }

    func vaultChanged() { onVaultChanged.forEach { $0() } }
    func noteSaved(_ url: URL?) { onNoteSaved.forEach { $0(url) } }
    func noteOpened(_ url: URL) { onNoteOpened.forEach { $0(url) } }
    func windowFocused() { onWindowFocused.forEach { $0() } }
}
#endif
