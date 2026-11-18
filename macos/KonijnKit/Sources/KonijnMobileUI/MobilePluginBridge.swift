#if os(iOS)
// The app as plugins see it on iOS: KonijnPlugins' PluginHostApp over the
// workspace and its editor, as KonijnUI's PluginBridge is on the Mac. What
// iOS has no counterpart for yet (the planner, the sidebar's own state) is
// reported as off and asked for in vain.

import UIKit
import KonijnCore
import KonijnEditor
import KonijnPlugins

@MainActor
final class MobilePluginBridge: PluginHostApp {
    weak var workspace: MobileWorkspace?

    init(workspace: MobileWorkspace) {
        self.workspace = workspace
    }

    var editor: MobileEditorController? { workspace?.editor }

    /// A note is showing (on iPhone the list may be, with the editor
    /// holding the last note behind it).
    var noteShown: Bool { workspace?.selection != nil && editor?.url != nil }

    // MARK: App

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.0"
    }

    var isDarkAppearance: Bool {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return (window?.traitCollection ?? UITraitCollection.current).userInterfaceStyle == .dark
    }

    // MARK: State

    var workspaceState: PluginWorkspaceState {
        guard let w = workspace, let vault = w.vault.vault else { return PluginWorkspaceState(vaultRoot: nil) }
        return PluginWorkspaceState(vaultRoot: vault.root, vaultName: vault.name, plannerVisible: false,
                                    sidebarVisible: w.selection == nil || UIDevice.current.userInterfaceIdiom != .phone,
                                    history: w.history.urls, historyIndex: max(w.history.index, 0))
    }

    /// The note is never in a reading view on iOS: it shows rendered until
    /// the keyboard comes up, and is editable all along.
    var editorState: PluginEditorState {
        guard noteShown, let e = editor else { return PluginEditorState(note: nil) }
        let s = e.selection
        return PluginEditorState(note: e.url, version: e.version, anchor: s.anchor, head: s.head,
                                 focused: e.focused, dirty: e.isDirty, reading: false)
    }

    var editorText: String { noteShown ? editor?.noteText ?? "" : "" }

    // MARK: Workspace

    func rescanVault() {
        Task { await workspace?.vault.rescan() }
    }

    func openNote(_ url: URL) { workspace?.open(url) }

    /// Editing brings the keyboard up; reading puts it away.
    func setReadingMode(_ reading: Bool) {
        if reading { editor?.endEditing() } else if noteShown { editor?.focus() }
    }

    func revealLine(_ line: Int) {
        if noteShown { editor?.revealLine(line) }
    }

    /// The title is renamed in an alert on iOS (as from the title menu).
    func focusTitle() {
        if let note = workspace?.selection { workspace?.renaming = note }
    }

    func goBack() { workspace?.goBack() }
    func goForward() { workspace?.goForward() }
    func setPlannerVisible(_ visible: Bool) {}
    func setSidebarVisible(_ visible: Bool) {}
    func revealInSidebar(_ url: URL) {}

    func openVault(_ url: URL) {
        Task { await workspace?.vault.open(.path(url.path(percentEncoded: false))) }
    }

    func movePath(_ from: URL, to: URL, updateLinks: Bool) throws {
        guard let workspace else { throw PluginAppError("no vault is open") }
        try workspace.move(from, to: to, updateLinks: updateLinks)
    }

    func trashPath(_ url: URL) { workspace?.trash(url) }

    func pluginChangedFiles(_ urls: [URL]) {
        if editor?.url != nil { editor?.syncWithDisk() }
        Task { await workspace?.vault.rescan() }
    }

    // MARK: Editor

    func applyEdits(_ edits: [PluginTextEdit], reveal: Bool) -> Bool {
        guard noteShown, let editor else { return false }
        return editor.apply(edits.map { TextEdit($0.range, $0.text) }, reveal: reveal)
    }

    func replaceEditorText(_ text: String) -> Bool {
        guard noteShown, let editor else { return false }
        return editor.replaceText(text)
    }

    func setEditorSelection(anchor: Int, head: Int, reveal: Bool) {
        if noteShown { editor?.setSelection(Selection(anchor, head), reveal: reveal) }
    }

    func scrollEditor(toOffset offset: Int, center: Bool) {
        if noteShown { editor?.scroll(toOffset: offset, center: center) }
    }

    func focusEditor() {
        if noteShown { editor?.focus() }
    }

    func saveNote() { editor?.saveNow() }

    // MARK: Interface

    func showNotice(_ message: String, timeout: TimeInterval) {
        workspace?.showToast(message, timeout: timeout)
    }

    func pick(_ items: [PluginPickItem], placeholder: String, selected: Int) async -> Int? {
        guard let workspace else { return nil }
        return await workspace.pick(items, placeholder: placeholder, selected: selected)
    }

    func prompt(title: String?, placeholder: String, value: String?) async -> String? {
        guard let workspace else { return nil }
        return await workspace.prompt(title: title, placeholder: placeholder, value: value ?? "")
    }

    func confirm(_ confirmation: PluginConfirmation) async -> Bool {
        guard let workspace else { return false }
        return await workspace.confirm(confirmation)
    }

    // MARK: Commands

    /// The workspace shows the manager's list (it is current by the time
    /// any of these is called).
    func commandsChanged() {
        workspace?.pluginCommands = workspace?.plugins?.pluginCommands ?? []
    }

    func addPluginCommand(_ command: PluginCommand) { commandsChanged() }
    func updatePluginCommand(_ command: PluginCommand) { commandsChanged() }
    func removePluginCommand(_ id: String) { commandsChanged() }
    func removePluginCommands(plugin: String) { commandsChanged() }

    func runBuiltinCommand(_ id: String) -> Bool {
        workspace?.runBuiltin(id) ?? false
    }

    var commandInfos: [PluginCommandInfo] {
        guard let workspace else { return [] }
        let builtin = workspace.builtinKeys().map { PluginCommandInfo(id: $0.id, name: $0.name, owner: "konijn", hotkeys: $0.keys) }
        let plugin = workspace.pluginCommands.map { c in
            PluginCommandInfo(id: c.id, name: c.name, owner: c.plugin, hotkeys: c.hotkeys, when: c.when.rawValue)
        }
        return builtin + plugin
    }

    var activeShortcuts: [PluginShortcut] {
        guard let workspace else { return [] }
        let builtin = workspace.builtinKeys().flatMap { c in c.keys.map { PluginShortcut(keys: $0, command: c.id, context: c.context) } }
        let plugin = workspace.pluginCommands.flatMap { c in c.hotkeys.map { PluginShortcut(keys: $0, command: c.id, context: c.when.context) } }
        return builtin + plugin
    }

    // MARK: System

    func openExternalURL(_ url: String) {
        if let u = URL(string: url) { UIApplication.shared.open(u) }
    }

    /// The Files app at the item's folder.
    func revealInFinder(_ url: URL) {
        let folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        if let files = URL(string: "shareddocuments://" + folder.path(percentEncoded: true)) { UIApplication.shared.open(files) }
    }

    func readClipboard() -> String { UIPasteboard.general.string ?? "" }

    func writeClipboard(_ text: String) { UIPasteboard.general.string = text }
}
#endif
