// JavaScript plugins (docs/plugins-guide.md): finding them, turning them on
// and off, keeping their view of Konijn up to date, and carrying out what
// they ask for on the main thread, the way the user's own actions are
// carried out.
//
// Plugins live in the vault, in `.konijn/plugins/<id>/` (with their
// settings and data); built-in ones ship inside Konijn. Their code runs on
// the plugin thread (`PluginHost`).
//
// The app owns one manager, gives it a `PluginHostApp`, and tells it what
// happens. Everything here runs on the main actor.
//
//   setVault(root)            a vault opened, closed or changed
//   scheduleSync()            the editor (text, selection, focus, mode) or the
//                             workspace (note, planner, sidebar, history) changed
//   keymapChanged()           the command registry applied a change
//   vaultChanged()            files may have changed (save, rescan, watcher)
//   noteSaved(), windowFocused(), appearanceChanged()
//   commandRan(id, source)    a built-in command is about to run (palette, menu, key, bar, Shortcuts)
//   runPluginCommand(id, …)   run a plugin command (menu, key, palette, bar, Shortcuts)
//   whenHolds(when)           the registry asks whether a plugin command applies
//   openURL(url)              a `konijn://` URL arrived (false: not a plugin link)
//   shutdown()                the app quits

public import Foundation
import KonijnCore

@MainActor
public final class PluginManager {
    public weak var app: (any PluginHostApp)?
    public let options: PluginOptions
    let builtins: [BuiltinPlugin]
    private let host: PluginHost
    private let relay: Relay

    /// The open vault (nil: none, and no plugins run).
    public internal(set) var root: URL?
    /// The vault's plugins, built-in ones first.
    public internal(set) var entries: [PluginEntry] = []
    /// Called whenever entries change (status, schema, enabled), for
    /// Settings ▸ Plugins.
    public var onChange: (() -> Void)?

    var mirror: Mirror
    /// What the workspace looked like when last sent to the plugins.
    var seen = Seen()
    var syncPending = false
    /// Plugin commands, in the order they were added.
    var commands: [PluginCommand] = []
    /// The running load of each plugin (`LoadSpec.generation`).
    var generations: [String: Int] = [:]
    var lastGeneration = 0
    /// Loads being unloaded, and the vault each ran in: what their
    /// `onunload` asks for is still carried out in that vault.
    var unloading: [Int: String] = [:]
    /// Links for plugins still starting (a link that launched the app),
    /// handed over once they run.
    var pendingLinks: [String: [(path: String, params: JSONObject)]] = [:]
    nonisolated(unsafe) private var reloadTimer: (any DispatchSourceTimer)?

    /// Start the plugin thread. Plugins load when a vault opens (`setVault`).
    public init(app: (any PluginHostApp)?, options: PluginOptions = .standard, builtins: [BuiltinPlugin] = BuiltinPlugin.bundled) {
        self.app = app
        self.options = options
        self.builtins = builtins
        let relay = Relay()
        self.relay = relay
        host = PluginHost(options: options) { [relay] message in
            DispatchQueue.main.async { [relay] in
                MainActor.assumeIsolated { relay.manager?.handle(message) }
            }
        }
        mirror = Mirror(version: app?.appVersion ?? "", locale: options.locale)
        relay.manager = self
        // Reload a vault plugin when its code changes (while you develop it).
        if let interval = options.autoReloadInterval {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [relay] in
                MainActor.assumeIsolated { relay.manager?.reloadChanged() }
            }
            timer.resume()
            reloadTimer = timer
        }
    }

    deinit {
        reloadTimer?.cancel()
        host.shutdown()
    }

    /// Unload every plugin (their `onunload` runs) and end the plugin thread,
    /// waiting up to `timeout` for it (call when the app quits).
    public func shutdown(timeout: TimeInterval = 1) {
        reloadTimer?.cancel()
        reloadTimer = nil
        host.shutdown(wait: timeout)
    }

    // MARK: - The vault's plugins

    static func pluginsDir(_ root: URL) -> URL {
        Vault.configFolder(root).appending(path: "plugins", directoryHint: .isDirectory)
    }

    static func enabledFile(_ root: URL) -> URL {
        Vault.configFolder(root).appending(path: "plugins.json")
    }

    /// `<vault>/.konijn/plugins` (nil without a vault).
    public var pluginsFolder: URL? { root.map(PluginManager.pluginsDir) }

    /// The plugins folder, created if needed (Settings ▸ Plugins ▸ Show Folder).
    public func makePluginsFolder() -> URL? {
        guard let dir = pluginsFolder else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A plugin's log file (it may not exist yet).
    public func logURL(for id: String) -> URL {
        options.logFolder.appending(path: "\(id).log")
    }

    public func entry(_ id: String) -> PluginEntry? {
        entries.first { $0.id == id }
    }

    /// Built-in plugins, then the vault's (a vault plugin with a built-in's
    /// id takes its place, so it can be developed further).
    func discover(_ root: URL) -> [PluginEntry] {
        var enabled: [String: Bool] = [:]
        if let text = try? String(contentsOf: PluginManager.enabledFile(root), encoding: .utf8),
           case .object(let o)? = JSONValue.parse(text) {
            for (k, v) in o {
                guard let b = v.bool else {
                    enabled = [:]
                    break
                }
                enabled[k] = b
            }
        }
        var out: [PluginEntry] = []
        func add(_ manifest: Manifest, builtin: Bool) {
            guard Manifest.validID(manifest.id) else { return }
            let dir = PluginManager.pluginsDir(root).appending(path: manifest.id, directoryHint: .isDirectory)
            var settings = JSONObject()
            if let text = try? String(contentsOf: dir.appending(path: "settings.json"), encoding: .utf8),
               case .object(let o)? = JSONValue.parse(text) {
                settings = o
            }
            out.removeAll { $0.id == manifest.id }
            out.append(PluginEntry(manifest: manifest, builtin: builtin, dir: dir, enabled: enabled[manifest.id] ?? builtin,
                                   status: .off, settings: settings))
        }
        for b in builtins { add(b.manifest, builtin: true) }
        let dir = PluginManager.pluginsDir(root)
        let folders = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { Support.isFile($0.appending(path: "manifest.json")) }
            .sorted { byteOrder($0.lastPathComponent, $1.lastPathComponent) }
        for folder in folders {
            guard let text = try? String(contentsOf: folder.appending(path: "manifest.json"), encoding: .utf8),
                  let m = Manifest(json: text), folder.lastPathComponent == m.id
            else { continue }
            add(m, builtin: false)
        }
        return out
    }

    /// The vault changed (or closed): turn off its plugins and start the new one's.
    /// Each plugin hears `workspace:vault-open` once its `onload` is done.
    public func setVault(_ root: URL?) {
        for id in entries.map(\.id) { stop(id) }
        entries = root.map(discover) ?? []
        self.root = root
        seen = Seen()
        syncNow()
        for e in entries where e.enabled { start(e.id) }
        onChange?()
    }

    /// Look at the vault's plugin folder again (Settings ▸ Plugins ▸ Reload All).
    public func rediscover() {
        setVault(root)
    }

    func code(of e: PluginEntry) -> String? {
        if e.builtin { return builtins.first { $0.manifest.id == e.id }?.code }
        return try? String(contentsOf: e.codeURL, encoding: .utf8)
    }

    static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
    }

    func start(_ id: String) {
        guard let root, let i = entries.firstIndex(where: { $0.id == id }) else { return }
        let e = entries[i]
        guard let code = code(of: e) else {
            let message = "can’t read \(e.manifest.mainFile)"
            entries[i].status = .failed(message)
            notice("\(e.manifest.name) stopped: \(message)")
            onChange?()
            return
        }
        entries[i].codeStamp = e.builtin ? nil : PluginManager.modified(e.codeURL)
        entries[i].status = .starting
        entries[i].schema = []
        lastGeneration += 1
        generations[id] = lastGeneration
        host.send(.load(LoadSpec(manifest: e.manifest, code: code, dataDir: PluginManager.pluginsDir(root).appending(path: id),
                                 settings: e.settings, generation: lastGeneration)))
        onChange?()
    }

    func stop(_ id: String) {
        if let g = generations.removeValue(forKey: id) {
            unloading[g] = root.map { $0.standardizedFileURL.path(percentEncoded: false) } ?? ""
        }
        host.send(.unload(plugin: id))
        pendingLinks[id] = nil
        removeCommands(ofPlugin: id)
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].status = .off }
    }

    /// Turn a plugin on or off (Settings ▸ Plugins), remembered in the vault's
    /// `.konijn/plugins.json`.
    public func setEnabled(_ id: String, _ on: Bool) {
        guard let root else { return }
        var map = JSONObject()
        for i in entries.indices {
            if entries[i].id == id { entries[i].enabled = on }
            map[entries[i].id] = .bool(entries[i].enabled)
        }
        try? writeAtomic(PluginManager.enabledFile(root), JSONValue.object(map).fileText)
        if on { start(id) } else { stop(id) }
        onChange?()
    }

    /// Stop and start a plugin again (Settings ▸ Plugins ▸ Reload).
    public func reload(_ id: String) {
        stop(id)
        start(id)
    }

    /// Reload enabled vault plugins whose code changed on disk.
    func reloadChanged() {
        let changed = entries.filter { e in
            !e.builtin && e.enabled && e.status != .off && PluginManager.modified(e.codeURL) != e.codeStamp
        }
        for e in changed { reload(e.id) }
    }

    // MARK: - Settings

    /// Change a plugin setting (its group in Settings ▸ Plugins): saved in its
    /// `settings.json`, and the plugin's live values follow. Text values
    /// should be trimmed by the caller (`PluginSetting.Kind.text`).
    public func setSetting(_ id: String, _ key: String, _ value: JSONValue) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].settings[key] = value
        try? writeAtomic(entries[i].dir.appending(path: "settings.json"), JSONValue.object(entries[i].settings).fileText)
        host.send(.setting(plugin: id, key: key, value: value))
    }

    /// The saved value, else the declared default, else `null`.
    public func settingValue(_ id: String, _ key: String) -> JSONValue {
        guard let e = entry(id) else { return .null }
        return e.settings[key] ?? e.schema.first { $0.key == key }?.spec["default"] ?? .null
    }

    /// The settings a plugin declared, in order (shown while it runs).
    public func settings(of id: String) -> [PluginSetting] {
        entry(id)?.schema.map { PluginSetting(key: $0.key, spec: $0.spec) } ?? []
    }

    /// A `folder` setting's choices: the vault root, then every folder of
    /// the vault, sorted case-insensitively.
    public func folderChoices() -> [PluginChoice] {
        guard let root else { return [PluginChoice(value: "", title: "Vault root")] }
        let folders = listVault(root).folders.enumerated()
            .sorted { a, b in
                let (x, y) = (a.element.lowercased(), b.element.lowercased())
                return x != y ? byteOrder(x, y) : a.offset < b.offset
            }
            .map(\.element)
        return [PluginChoice(value: "", title: "Vault root")] + folders.map { PluginChoice(value: $0, title: $0) }
    }

    // MARK: - What plugins see

    var running: Bool { entries.contains { $0.status.isActive } }

    /// Anything shown may have changed: update what plugins see (soon, once).
    /// Call after every editor change (text, selection, focus, mode) and
    /// workspace change (note opened, planner, sidebar, history).
    public func scheduleSync() {
        guard running, !syncPending else { return }
        syncPending = true
        DispatchQueue.main.async { [relay] in
            MainActor.assumeIsolated {
                guard let m = relay.manager else { return }
                m.syncPending = false
                m.syncNow()
            }
        }
    }

    /// Send plugins Konijn's current state, and events for what changed.
    func syncNow() {
        guard let app else { return }
        let ws = app.workspaceState
        let ed = app.editorState
        let root = ws.vaultRoot
        let note = ed.note.flatMap { n in root.flatMap { relativePath($0, n) } }
        let s = Seen(
            root: root.map { $0.standardizedFileURL.path(percentEncoded: false) },
            note: note,
            mode: ed.reading ? "reading" : "editing",
            view: ws.plannerVisible ? "planner" : "editor",
            sidebar: ws.sidebarVisible,
            history: ws.history.compactMap { h in root.flatMap { relativePath($0, h) } },
            historyIndex: ws.historyIndex,
            version: ed.version,
            anchor: ed.anchor,
            head: ed.head,
            focused: ed.focused,
            dirty: ed.dirty)
        let previous = seen
        if s == previous && mirror.root?.standardizedFileURL == root?.standardizedFileURL { return }
        let textChanged = s.version != previous.version || s.note != previous.note || (mirror.editor.note == .null && note != nil)
        let text = textChanged ? app.editorText : mirror.editor.text
        let vaultInfo: JSONValue = root.map { ["name": .string(ws.vaultName), "path": .string($0.path(percentEncoded: false))] } ?? .null
        let noteRef = note.map(Support.noteRef) ?? .null
        mirror.version = app.appVersion
        mirror.root = root
        mirror.workspace = [
            "vault": vaultInfo,
            "activeNote": noteRef,
            "mode": .string(s.mode),
            "view": .string(s.view),
            "sidebarVisible": .bool(s.sidebar),
            "history": ["notes": .strings(s.history), "index": .int(s.historyIndex)],
        ]
        mirror.dark = app.isDarkAppearance
        mirror.editor = EditorMirror(note: noteRef, text: text, version: s.version, anchor: s.anchor, head: s.head, focused: s.focused, dirty: s.dirty)
        seen = s
        host.send(.state(mirror))
        // Events, after the state they describe. (`workspace:vault-open`
        // goes to each plugin once it has loaded: `onStatus`.)
        if s.note != previous.note {
            emit("workspace:note-open", [noteRef])
        } else if s.version != previous.version {
            emit("editor:change", [["version": .int(s.version)]])
        }
        if s.mode != previous.mode { emit("workspace:mode-change", [.string(s.mode)]) }
        if s.view != previous.view { emit("workspace:view-change", [.string(s.view)]) }
        if (s.anchor, s.head) != (previous.anchor, previous.head) && s.note == previous.note {
            emit("editor:selection", [["anchor": .int(s.anchor), "head": .int(s.head)]])
        }
    }

    func emit(_ name: String, _ args: JSONValue, to plugin: String? = nil) {
        host.send(.event(name: name, args: args, plugin: plugin))
    }

    /// Commands or shortcuts changed (call from the registry's change
    /// callback): plugins see the new ones.
    public func keymapChanged() {
        guard let app else { return }
        mirror.commands = app.commandInfos.map(\.json)
        mirror.shortcuts = app.activeShortcuts
        host.send(.state(mirror))
        emit("keymap:change", [])
    }

    /// Files in the vault may have changed (a save, a rescan, the watcher).
    public func vaultChanged() {
        if running { host.send(.vaultChanged) }
    }

    /// The open note was saved.
    public func noteSaved() {
        guard running, let note = seen.note else { return }
        emit("editor:save", [Support.noteRef(note)])
    }

    /// The main window became active.
    public func windowFocused() {
        if running { emit("workspace:window-focus", []) }
    }

    /// The effective appearance changed (light ↔ dark).
    public func appearanceChanged() {
        guard running, let app else { return }
        mirror.dark = app.isDarkAppearance
        host.send(.state(mirror))
        emit("system:appearance-change", [.bool(mirror.dark)])
    }

    /// A built-in command is about to run (from the palette, a menu, a
    /// shortcut, a bar button, Shortcuts or `app.commands.run`): plugins
    /// listening to `app.commands.on("run")` hear of it. Call it once per
    /// run, only when the command does run, and not for plugin commands
    /// (`runPluginCommand` tells of those).
    public func commandRan(_ id: String, source: PluginCommandSource) {
        if running { emit("commands:run", [["id": .string(id), "source": .string(source.rawValue)]]) }
    }

    // MARK: - Commands

    /// Whether a plugin command's `when` holds now. Uses the state last
    /// sent to plugins, so it can be asked from inside the app's own updates.
    /// (`editor` means a note is open and the planner isn't shown.)
    public func whenHolds(_ when: PluginWhen) -> Bool {
        let planner = seen.view == "planner"
        switch when {
        case .always: return true
        case .vault: return seen.root != nil || root != nil
        case .note: return seen.note != nil
        case .editor: return seen.note != nil && !planner
        case .planner: return planner
        }
    }

    /// The plugin commands registered now.
    public var pluginCommands: [PluginCommand] { commands }

    /// Run a plugin command (palette, menu, shortcut, bar, Shortcuts, API),
    /// announced to plugins as `commands:run` first. False if there is no
    /// such command, it is disabled, or its `when` doesn't hold.
    @discardableResult
    public func runPluginCommand(_ id: String, source: PluginCommandSource, args: JSONValue? = nil) -> Bool {
        // The plugin sees the state the command was run in, even if the
        // deferred sync of the last change hasn't happened yet.
        syncNow()
        guard let c = commands.first(where: { $0.id == id }), c.enabled, whenHolds(c.when) else { return false }
        commandRan(id, source: source)
        host.send(.command(plugin: c.plugin, id: id, source: source.rawValue, args: args))
        return true
    }

    /// Whether a plugin command can run now (it exists, is enabled and its
    /// `when` holds): menus grey out the others.
    public func canRunPluginCommand(_ id: String) -> Bool {
        guard let c = commands.first(where: { $0.id == id }) else { return false }
        return c.enabled && whenHolds(c.when)
    }

    func removeCommands(ofPlugin plugin: String) {
        commands.removeAll { $0.plugin == plugin }
        app?.removePluginCommands(plugin: plugin)
    }

    // MARK: - Links

    /// `konijn://plugin/<id>/<path>?<query>`: to the plugin's handler for
    /// `path` if it is running, or once it is if it is starting (dropped
    /// otherwise). False if `url` isn't one of these links.
    @discardableResult
    public func openURL(_ url: String) -> Bool {
        // `larch://`, `safire://`: links made under the app's older names.
        guard let prefix = ["konijn://plugin/", "larch://plugin/", "safire://plugin/"].first(where: url.hasPrefix) else { return false }
        let rest = String(url.dropFirst(prefix.count))
        let (target, query) = PluginManager.split(rest, at: "?")
        let (id, path) = PluginManager.split(target, at: "/")
        var params: [String: String] = [:]
        for part in query.split(separator: "&", omittingEmptySubsequences: true) {
            let (k, v) = PluginManager.split(String(part), at: "=")
            params[Support.percentDecode(k)] = Support.percentDecode(v)
        }
        let sorted = params.sorted { byteOrder($0.key, $1.key) }.map { ($0.key, JSONValue.string($0.value)) }
        let trimmed = Support.percentDecode(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        switch entries.first(where: { $0.id == id })?.status {
        case .running?:
            syncNow()
            host.send(.uri(plugin: id, path: trimmed, params: JSONObject(sorted)))
        case .starting?:
            pendingLinks[id, default: []].append((trimmed, JSONObject(sorted)))
        default:
            break
        }
        return true
    }

    public func openURL(_ url: URL) -> Bool {
        openURL(url.absoluteString)
    }

    static func split(_ s: String, at c: Character) -> (String, String) {
        guard let i = s.firstIndex(of: c) else { return (s, "") }
        return (String(s[..<i]), String(s[s.index(after: i)...]))
    }

    // MARK: - From the plugin thread

    func handle(_ message: FromHost) {
        switch message {
        case .status(let plugin, let generation, let status):
            if status == .stopped {
                unloading[generation] = nil
                return
            }
            // A load that has since been replaced or turned off.
            guard generations[plugin] == generation else { return }
            onStatus(plugin, status)
        case .request(let plugin, let generation, let call, let method, let args):
            let current = generations[plugin] == generation && entries.contains { $0.id == plugin && $0.status.isActive }
            // What `onunload` asks for, in the vault it ran in (not one
            // opened since).
            let finishing = unloading[generation].map { $0 == (root.map { $0.standardizedFileURL.path(percentEncoded: false) } ?? "") } ?? false
            guard current || finishing else { return }
            if let result = request(plugin, generation, call, method, args) {
                reply(plugin, generation, call, result)
            }
        }
    }

    func onStatus(_ plugin: String, _ status: HostStatus) {
        let name = pluginName(plugin)
        guard let i = entries.firstIndex(where: { $0.id == plugin }) else { return }
        switch status {
        case .running:
            if entries[i].status == .starting { entries[i].status = .running }
            syncNow()
            keymapChanged()
            // The vault is open: the plugin has just loaded in it.
            if let info = mirror.workspace["vault"], !info.isNull {
                emit("workspace:vault-open", [info], to: plugin)
            }
            for link in pendingLinks.removeValue(forKey: plugin) ?? [] {
                host.send(.uri(plugin: plugin, path: link.path, params: link.params))
            }
        case .failed(let message):
            entries[i].status = .failed(message)
            pendingLinks[plugin] = nil
            removeCommands(ofPlugin: plugin)
            notice("\(name) stopped: \(message)")
        case .stopped:
            break
        }
        onChange?()
    }

    func pluginName(_ id: String) -> String {
        entry(id)?.manifest.name ?? id
    }

    /// Answer a request (after updating what plugins see, so a resolved
    /// promise always finds the state it caused), to the load that asked.
    func reply(_ plugin: String, _ generation: Int, _ call: UInt64, _ result: Result<JSONValue, PluginAPIError>) {
        if call == 0 {
            if case .failure(let e) = result {
                let text = switch e {
                case .failed(let m): m
                case .permission(let p): p
                }
                FileHandle.standardError.write(Data("konijn: plugin \(plugin): \(text)\n".utf8))
            }
            return
        }
        syncNow()
        host.send(.reply(plugin: plugin, generation: generation, call: call, result: result))
    }

    /// A short message at the bottom of the main window (4 s by default).
    func notice(_ text: String, timeout: TimeInterval? = nil) {
        app?.showNotice(text, timeout: timeout ?? 4)
    }
}

/// What the workspace looked like when last sent to the plugins.
struct Seen: Equatable {
    var root: String?
    var note: String?
    var mode = ""
    var view = ""
    var sidebar = false
    var history: [String] = []
    var historyIndex = 0
    var version = 0
    var anchor = 0
    var head = 0
    var focused = false
    var dirty = false
}

/// Lets the plugin thread's messages find the manager without keeping it alive.
private final class Relay: @unchecked Sendable {
    nonisolated(unsafe) weak var manager: PluginManager?
}
