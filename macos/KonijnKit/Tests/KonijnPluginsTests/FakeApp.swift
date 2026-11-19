// A stand-in for KonijnUI: an editor that is a string, a workspace that is
// a few flags, and a command registry resolved with KonijnCore's Keymap.
// It tells the manager about changes the way the app will.

import Foundation
import KonijnCore
@testable import KonijnPlugins

@MainActor
final class FakeApp: PluginHostApp {
    let root: URL
    weak var manager: PluginManager?

    var appVersion = "0.2.0"
    var isDarkAppearance = false
    var plannerVisible = false
    var sidebarVisible = true
    var history: [URL] = []
    var historyIndex = 0

    var note: URL?
    var text = ""
    var format = TextFormat()
    var version = 0
    var anchor = 0
    var head = 0
    var focused = true
    var dirty = false
    var reading = false
    var readOnly = false

    // What plugins did.
    var notices: [String] = []
    var timeouts: [TimeInterval] = []
    var commands: [PluginCommand] = []
    var ranBuiltins: [String] = []
    var opened: [URL] = []
    var changedFiles: [URL] = []
    var revealedLines: [Int] = []
    var titleFocused = 0
    var sidebarRevealed: [URL] = []
    var openedVaults: [URL] = []
    var externalURLs: [String] = []
    var finderReveals: [URL] = []
    var scrolls: [String] = []
    var saves = 0
    var rescans = 0
    var editorFocused = 0
    var clipboard = ""
    var lastPick: (items: [PluginPickItem], placeholder: String, selected: Int)?
    var pickAnswer: ([PluginPickItem]) -> Int? = { _ in nil }
    var lastPrompt: (title: String?, placeholder: String, value: String?)?
    var promptAnswer: String?
    var lastConfirm: PluginConfirmation?
    var confirmAnswer = true

    /// Built-in commands: id, name, keys, context.
    var builtins: [(String, String, [String], String?)] = [
        ("go.back", "Back", ["cmd-[", "alt-cmd-left"], nil),
        ("file.save", "Save", ["cmd-s"], nil),
        ("text.select-line-start", "Select to Line Start", ["cmd-shift-left", "shift-home"], "Editor"),
    ]

    init(root: URL) {
        self.root = root
    }

    func notify() { manager?.scheduleSync() }

    // MARK: Test helpers

    /// The user typed: the text is now `t`.
    func setText(_ t: String, caret: Int? = nil) {
        text = t
        version += 1
        dirty = true
        let c = caret ?? t.utf16.count
        anchor = c
        head = c
        notify()
    }

    func select(_ a: Int, _ h: Int) {
        anchor = a
        head = h
        notify()
    }

    /// The UTF-16 offset of the start of `line`.
    func offset(ofLine line: Int) -> Int {
        var o = 0
        for (i, l) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i == line { return o }
            o += l.utf16.count + 1
        }
        return text.utf16.count
    }

    var caretLine: Int {
        String(decoding: Array(text.utf16)[..<head], as: UTF16.self).count(where: { $0 == "\n" })
    }

    // MARK: State

    var workspaceState: PluginWorkspaceState {
        PluginWorkspaceState(vaultRoot: root, vaultName: root.lastPathComponent, plannerVisible: plannerVisible,
                             sidebarVisible: sidebarVisible, history: history, historyIndex: historyIndex)
    }

    var editorState: PluginEditorState {
        PluginEditorState(note: note, version: version, anchor: anchor, head: head, focused: focused, dirty: dirty, reading: reading)
    }

    var editorText: String { note == nil ? "" : text }

    // MARK: Workspace

    func rescanVault() { rescans += 1 }

    func load(_ url: URL) {
        if dirty { saveNote() }
        let file = try? Disk.readNote(url)
        note = url
        text = file?.text ?? ""
        format = file?.format ?? TextFormat()
        version += 1
        anchor = 0
        head = 0
        dirty = false
        opened.append(url)
        notify()
    }

    func openNote(_ url: URL) {
        load(url)
        history = Array(history.prefix(historyIndex + 1)) + [url]
        historyIndex = history.count - 1
        notify()
    }

    func setReadingMode(_ r: Bool) {
        reading = r
        notify()
    }

    func revealLine(_ line: Int) {
        revealedLines.append(line)
        let o = offset(ofLine: line)
        select(o, o)
    }

    func focusTitle() { titleFocused += 1 }

    func goBack() {
        guard historyIndex > 0 else { return }
        historyIndex -= 1
        load(history[historyIndex])
    }

    func goForward() {
        guard historyIndex + 1 < history.count else { return }
        historyIndex += 1
        load(history[historyIndex])
    }

    func setPlannerVisible(_ v: Bool) {
        plannerVisible = v
        notify()
    }

    var plannerDays: [String] = []

    func showPlanner(day: String) {
        plannerDays.append(day)
        setPlannerVisible(true)
    }

    func setSidebarVisible(_ v: Bool) {
        sidebarVisible = v
        notify()
    }

    func revealInSidebar(_ url: URL) { sidebarRevealed.append(url) }

    func openVault(_ url: URL) { openedVaults.append(url) }

    func movePath(_ from: URL, to: URL, updateLinks: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: from.path) else { throw PluginAppError("no such file") }
        guard !fm.fileExists(atPath: to.path) else { throw PluginAppError("a file with that name already exists") }
        if note == from, dirty { saveNote() }
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: from, to: to)
        if note == from { note = to }
        notify()
    }

    func trashPath(_ url: URL) throws {
        if url.lastPathComponent == "Locked.md" { throw PluginAppError("Locked.md is locked") }
        try? FileManager.default.removeItem(at: url)
        if note == url {
            note = nil
            text = ""
            version += 1
        }
        notify()
    }

    func pluginChangedFiles(_ urls: [URL]) { changedFiles += urls }

    // MARK: Editor

    func applyEdits(_ edits: [PluginTextEdit], reveal: Bool) -> Bool {
        guard !readOnly else { return false }
        var units = Array(text.utf16)
        func map(_ o: Int) -> Int {
            var shift = 0
            for e in edits where e.range.upperBound <= o { shift += e.text.utf16.count - e.range.count }
            if let e = edits.first(where: { $0.range.lowerBound < o && o < $0.range.upperBound }) { return e.range.lowerBound + shift }
            return o + shift
        }
        let (a, h) = (map(anchor), map(head))
        for e in edits.reversed() { units.replaceSubrange(e.range, with: Array(e.text.utf16)) }
        text = String(decoding: units, as: UTF16.self)
        version += 1
        dirty = true
        anchor = a
        head = h
        notify()
        return true
    }

    func replaceEditorText(_ t: String) -> Bool {
        guard !readOnly else { return false }
        text = t
        version += 1
        dirty = true
        anchor = min(anchor, t.utf16.count)
        head = min(head, t.utf16.count)
        notify()
        return true
    }

    func setEditorSelection(anchor a: Int, head h: Int, reveal: Bool) { select(a, h) }

    func scrollEditor(toOffset offset: Int, center: Bool) { scrolls.append("\(offset) \(center ? "center" : "nearest")") }

    func focusEditor() {
        editorFocused += 1
        focused = true
        notify()
    }

    func saveNote() {
        guard let note else { return }
        try? Disk.writeNote(note, text: text, format: format)
        dirty = false
        saves += 1
        manager?.noteSaved()
        manager?.vaultChanged()
        notify()
    }

    // MARK: Interface

    func showNotice(_ message: String, timeout: TimeInterval) {
        notices.append(message)
        timeouts.append(timeout)
    }

    func pick(_ items: [PluginPickItem], placeholder: String, selected: Int) async -> Int? {
        lastPick = (items, placeholder, selected)
        return pickAnswer(items)
    }

    func prompt(title: String?, placeholder: String, value: String?) async -> String? {
        lastPrompt = (title, placeholder, value)
        return promptAnswer
    }

    func confirm(_ confirmation: PluginConfirmation) async -> Bool {
        lastConfirm = confirmation
        return confirmAnswer
    }

    // MARK: Commands

    private var keymapPending = false

    /// The registry applies its changes once, after a batch.
    func scheduleKeymap() {
        guard !keymapPending else { return }
        keymapPending = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.keymapPending = false
                self.manager?.keymapChanged()
            }
        }
    }

    func addPluginCommand(_ c: PluginCommand) {
        commands.removeAll { $0.id == c.id }
        commands.append(c)
        scheduleKeymap()
    }

    func updatePluginCommand(_ c: PluginCommand) {
        if let i = commands.firstIndex(where: { $0.id == c.id }) { commands[i] = c }
    }

    func removePluginCommand(_ id: String) {
        commands.removeAll { $0.id == id }
        scheduleKeymap()
    }

    func removePluginCommands(plugin: String) {
        commands.removeAll { $0.plugin == plugin }
        scheduleKeymap()
    }

    func runBuiltinCommand(_ id: String) -> Bool {
        guard builtins.contains(where: { $0.0 == id }) else { return false }
        manager?.commandRan(id, source: .api)
        ranBuiltins.append(id)
        return true
    }

    var bindings: [KeyBinding] {
        let keys = builtins.map { CommandKeys(id: $0.0, defaults: $0.2, context: $0.3, isPlugin: false) }
            + commands.map { CommandKeys(id: $0.id, defaults: $0.hotkeys, context: $0.when.context, isPlugin: true) }
        return Keymap.resolve(keys, user: [:])
    }

    var commandInfos: [PluginCommandInfo] {
        let b = bindings
        func active(_ id: String) -> [String] { b.filter { $0.active && $0.command == id }.map(\.keys) }
        return builtins.map { PluginCommandInfo(id: $0.0, name: $0.1, owner: "konijn", hotkeys: active($0.0)) }
            + commands.map { PluginCommandInfo(id: $0.id, name: $0.name, owner: $0.plugin, hotkeys: active($0.id), when: $0.when.rawValue) }
    }

    var activeShortcuts: [PluginShortcut] {
        let contexts = Dictionary(uniqueKeysWithValues: builtins.map { ($0.0, $0.3 ?? "") } + commands.map { ($0.id, $0.when.context) })
        return bindings.filter(\.active).map { PluginShortcut(keys: $0.keys, command: $0.command, context: contexts[$0.command] ?? "") }
    }

    // MARK: System

    func openExternalURL(_ url: String) { externalURLs.append(url) }
    func revealInFinder(_ url: URL) { finderReveals.append(url) }
    func readClipboard() -> String { clipboard }
    func writeClipboard(_ t: String) { clipboard = t }
}

/// A vault with a fake app and a manager, for one test.
@MainActor
struct Rig {
    let root: URL
    let app: FakeApp
    let manager: PluginManager

    init(_ name: String = #function, builtins: [BuiltinPlugin] = [], timeLimit: Double = 2, autoReload: TimeInterval? = nil, locale: String = "en-US") {
        root = tempDir(name)
        app = FakeApp(root: root)
        manager = PluginManager(app: app, options: testOptions(tempDir(name + "logs"), timeLimit: timeLimit, locale: locale, autoReload: autoReload),
                                builtins: builtins)
        app.manager = manager
    }

    func url(_ rel: String) -> URL { root.appending(path: rel) }

    /// Put a plugin in the vault (`.konijn/plugins/<id>`), turned on.
    func addPlugin(_ id: String, name: String? = nil, permissions: [String] = [], code: String, enable: Bool = true) {
        let dir = url(".konijn/plugins/\(id)")
        let perms = permissions.map { "\"\($0)\"" }.joined(separator: ", ")
        write(#"{ "id": "\#(id)", "name": "\#(name ?? id)", "version": "1.0", "permissions": [\#(perms)] }"#, to: dir.appending(path: "manifest.json"))
        write(code, to: dir.appending(path: "main.js"))
        if enable {
            var map = (try? String(contentsOf: url(".konijn/plugins.json"), encoding: .utf8)).flatMap(JSONValue.parse)?.object ?? JSONObject()
            map[id] = true
            write(JSONValue.object(map).fileText, to: url(".konijn/plugins.json"))
        }
    }

    /// Open the vault and wait until `id` runs.
    func start(_ id: String) async throws {
        manager.setVault(root)
        guard await until({ manager.entry(id)?.status == .running }) else {
            throw TestFailure("\(id) didn't start: \(String(describing: manager.entry(id)?.status)) \(app.notices)")
        }
    }

    /// Wait for a notice that satisfies `match`.
    func notice(_ match: (String) -> Bool = { _ in true }, timeout: Double = 5 * timeScale) async -> String? {
        _ = await until(timeout: timeout) { app.notices.contains(where: match) }
        return app.notices.first(where: match)
    }

    /// Wait for the `done` notice of a scripted plugin, then the notices before it.
    func results(timeout: Double = 5) async throws -> [String] {
        guard await until(timeout: timeout, { app.notices.contains("done") }) else {
            throw TestFailure("not done: \(app.notices)")
        }
        return Array(app.notices.prefix { $0 != "done" })
    }
}
