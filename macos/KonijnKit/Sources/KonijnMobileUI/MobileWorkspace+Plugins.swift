#if os(iOS)
// The workspace's side of plugins on iOS: starting them with the vault,
// their commands as palette rows, bar buttons and menu items, and what they
// ask of the user (a notice, a choice from a list, a line of text, a yes or
// no). MobilePluginBridge is how plugins reach all this.

public import Foundation
import UIKit
import KonijnCore
import KonijnEditor
import KonijnPlugins
import KonijnDataview

/// Resumes a waiting plugin once, whichever way the question ends.
@MainActor
final class Answer<T: Sendable> {
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func callAsFunction(_ value: T) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

struct PickRequest {
    var items: [PluginPickItem]
    var placeholder: String
    var selected: Int
    let answer: Answer<Int?>
    /// Its sheet came up (so its going means no choice).
    var shown = false
}

struct PromptRequest: Identifiable {
    let id = UUID()
    var title: String?
    var placeholder: String
    var value: String
    let answer: Answer<String?>
}

struct ConfirmRequest: Identifiable {
    let id = UUID()
    var confirmation: PluginConfirmation
    let answer: Answer<Bool>
}

extension MobileWorkspace {
    // MARK: Starting

    /// A vault opened (or closed): its plugins start (or stop). Scripted
    /// runs have none.
    func vaultOpened(_ root: URL?) {
        if plugins == nil, root != nil, RootView.argument("--script") == nil { startPlugins() }
        plugins?.setVault(root)
        refreshKeyBindings()
        if root != nil, let url = pendingURL {
            pendingURL = nil
            _ = plugins?.openURL(url)
        }
        // Dataview blocks query this vault.
        DataviewService.shared.setVault(root)
        expandedFolders = []
    }

    private func startPlugins() {
        let bridge = MobilePluginBridge(workspace: self)
        var options = PluginOptions.standard
        // Plugins aren't developed on a phone: no watching their code.
        options.autoReloadInterval = nil
        setPlugins(PluginManager(app: bridge, options: options), bridge: bridge)
    }

    /// Back in the foreground.
    public func becameActive() {
        plugins?.windowFocused()
    }

    /// A `konijn://` link opened the app: `konijn://plugin/<id>/<path>` goes
    /// to the plugin's handler (`registerUriHandler`), once the vault and
    /// its plugins are up if the link launched the app. (Task links,
    /// `konijn://task/…`, are the Mac's.)
    public func openURL(_ url: URL) {
        guard let plugins, vault.vault != nil else {
            pendingURL = url
            return
        }
        _ = plugins.openURL(url)
    }

    // MARK: Commands

    /// A plugin command can run now (its `when`, from what is on screen).
    func pluginAvailable(_ c: PluginCommand) -> Bool {
        guard c.enabled else { return false }
        switch c.when {
        case .always: return true
        case .vault: return vault.vault != nil
        case .note, .editor: return selection != nil
        case .planner: return false
        }
    }

    func pluginPaletteCommand(_ c: PluginCommand, source: PluginCommandSource) -> PaletteCommand {
        let key = activeHotkeys(c.id).first.flatMap { KeyStroke(parsing: $0)?.display }
        return PaletteCommand(id: c.id, name: c.name, category: c.pluginName, shortcut: key, icon: c.icon,
                              enabled: pluginAvailable(c)) { [weak self] in
            self?.runPlugin(c.id, source: source)
        }
    }

    func runPlugin(_ id: String, source: PluginCommandSource) {
        plugins?.runPluginCommand(id, source: source)
    }

    /// `c`, telling plugins (`commands:run`) when it runs. Plugin commands
    /// tell of themselves.
    func announced(_ c: PaletteCommand, _ source: PluginCommandSource) -> PaletteCommand {
        guard !pluginCommands.contains(where: { $0.id == c.id }) else { return c }
        var out = c
        let run = c.run
        out.run = { [weak self] in
            self?.plugins?.commandRan(c.id, source: source)
            run()
        }
        return out
    }

    /// A built-in command by id, as plugins run it (`app.commands.run`):
    /// the app's, or the editor's in the open note. False if there is none.
    func runBuiltin(_ id: String) -> Bool {
        if let c = appPaletteCommands().first(where: { $0.id == id }) {
            if c.enabled {
                plugins?.commandRan(id, source: .api)
                c.run()
            }
            return true
        }
        guard EditorCommands.all.contains(where: { $0.id == id }) else { return false }
        if selection != nil {
            plugins?.commandRan(id, source: .api)
            _ = editor.run(id)
        }
        return true
    }

    // MARK: Shortcuts

    /// Resolve every command's shortcuts as the Mac does (the built-in
    /// defaults, the plugins', the user's keymap.json, protected keys and
    /// conflicts), give the editor's keys taken by plugin commands to them,
    /// and tell plugins once the changes of this moment are done.
    func refreshKeyBindings() {
        let builtin = builtinKeys().map { CommandKeys(id: $0.id, defaults: $0.keys, context: $0.context, isPlugin: false) }
        let plugin = pluginCommands.map { CommandKeys(id: $0.id, defaults: $0.hotkeys, context: $0.when.context, isPlugin: true) }
        let resolved = Keymap.resolve(builtin + plugin, user: Keymap.loadUser())
        if resolved != keyBindings { keyBindings = resolved }
        let pluginIDs = Set(pluginCommands.map(\.id))
        editor.takenKeys = Set(resolved.filter { $0.active && pluginIDs.contains($0.command) }.map(\.keys))
        guard !keymapPending else { return }
        keymapPending = true
        DispatchQueue.main.async { [weak self] in
            self?.keymapPending = false
            self?.plugins?.keymapChanged()
        }
    }

    /// A command's shortcuts that are in effect.
    func activeHotkeys(_ id: String) -> [String] {
        keyBindings.filter { $0.active && $0.command == id }.map(\.keys)
    }

    /// The built-in commands with their default shortcuts and key contexts
    /// (what plugins see of the keymap).
    func builtinKeys() -> [(id: String, name: String, keys: [String], context: String)] {
        let app = appPaletteCommands().map { ($0.id, $0.name, AppCommands.spec($0.id)?.defaults ?? [], "Workspace") }
        let edit = EditorCommands.all.map { ($0.id, $0.name, $0.defaults, "Editor") }
        return (app + edit).map { (id: $0.0, name: $0.1, keys: $0.2, context: $0.3) }
    }

    // MARK: Files

    /// Move a note or folder (plugins' `vault.rename`): parent folders are
    /// made; links follow a renamed note when asked; the open note follows.
    func move(_ from: URL, to: URL, updateLinks: Bool) throws {
        guard let v = vault.vault, let index = vault.index else { throw PluginAppError("no vault is open") }
        let fm = FileManager.default
        let fromPath = from.path(percentEncoded: false), toPath = to.path(percentEncoded: false)
        guard fm.fileExists(atPath: fromPath) else { throw PluginAppError("no such file") }
        if fm.fileExists(atPath: toPath), fromPath.lowercased() != toPath.lowercased() {
            throw PluginAppError("a file with that name already exists")
        }
        if let open = selection, affects(from, open) { editor.saveNow() }
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: from, to: to)
        let isFile = !((try? to.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        let oldStem = from.deletingPathExtension().lastPathComponent, newStem = to.deletingPathExtension().lastPathComponent
        if updateLinks, isFile, oldStem != newStem { _ = v.updateLinks(index, from: oldStem, to: newStem) }
        followMove(from: from, to: to)
        Task { await vault.rescan() }
    }

    // MARK: Asking the user

    /// A short message over the notes for `timeout` seconds.
    func showToast(_ message: String, timeout: TimeInterval) {
        toastTask?.cancel()
        toast = message
        UIAccessibility.post(notification: .announcement, argument: message)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(timeout, 1)))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// A list to choose from, like Quick Open; the chosen index, or nil.
    func pick(_ items: [PluginPickItem], placeholder: String, selected: Int) async -> Int? {
        answerPick(nil)
        return await withCheckedContinuation { c in
            picking = PickRequest(items: items, placeholder: placeholder, selected: selected, answer: Answer(c))
            present(.pick)
        }
    }

    func answerPick(_ index: Int?) {
        guard let request = picking else { return }
        picking = nil
        request.answer(index)
    }

    /// One line of text in an alert; nil if cancelled.
    func prompt(title: String?, placeholder: String, value: String) async -> String? {
        prompting?.answer(nil)
        return await withCheckedContinuation { c in
            searching = false
            prompting = PromptRequest(title: title, placeholder: placeholder, value: value, answer: Answer(c))
        }
    }

    func answerPrompt(_ text: String?) {
        guard let request = prompting else { return }
        prompting = nil
        request.answer(text)
    }

    /// A yes or no in an alert.
    func confirm(_ confirmation: PluginConfirmation) async -> Bool {
        confirming?.answer(false)
        return await withCheckedContinuation { c in
            searching = false
            confirming = ConfirmRequest(confirmation: confirmation, answer: Answer(c))
        }
    }

    func answerConfirm(_ yes: Bool) {
        guard let request = confirming else { return }
        confirming = nil
        request.answer(yes)
    }

    /// Show a sheet; one that is up goes first.
    func present(_ kind: Sheet) {
        searching = false
        if sheet == nil {
            sheet = kind
        } else {
            replaceSheet(with: kind)
        }
    }
}
#endif
