#if os(macOS)
// The app as plugins see it: KonijnPlugins' PluginHostApp over the window,
// the editor, the command registry and the pickers.

import AppKit
import KonijnCore
import KonijnEditor
import KonijnMarkdown
import KonijnPlugins
import KonijnSync

@MainActor
final class PluginBridge: PluginHostApp {
    weak var main: MainWindowController?
    let registry = CommandRegistry.shared

    init(main: MainWindowController) {
        self.main = main
    }

    var editor: EditorController? { main?.editor }

    // MARK: App

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.0"
    }

    var isDarkAppearance: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: State

    var workspaceState: PluginWorkspaceState {
        guard let main else { return PluginWorkspaceState(vaultRoot: nil) }
        return PluginWorkspaceState(
            vaultRoot: main.vault?.root, vaultName: main.vault?.name ?? "",
            plannerVisible: main.content.isShowingPlanner,
            sidebarVisible: !(main.split.splitViewItems.first?.isCollapsed ?? false),
            history: main.history.urls, historyIndex: main.history.index)
    }

    var editorState: PluginEditorState {
        guard let e = editor, let tv = e.textView else { return PluginEditorState(note: nil) }
        let r = tv.selectedRange()
        let reversed = tv.selectionAffinity == .upstream && r.length > 0
        return PluginEditorState(
            note: e.url, version: e.version,
            anchor: reversed ? NSMaxRange(r) : r.location, head: reversed ? r.location : NSMaxRange(r),
            focused: tv.window?.firstResponder === tv, dirty: e.isDirty, reading: e.mode == .reading)
    }

    var editorText: String { editor?.noteText ?? "" }

    // MARK: Workspace

    func rescanVault() { main?.rescanNow() }
    func openNote(_ url: URL) { main?.open(url) }
    func setReadingMode(_ reading: Bool) { editor?.setMode(reading ? .reading : .editing) }
    func revealLine(_ line: Int) { editor?.revealLine(line) }
    func focusTitle() {
        main?.content.showPlanner(false)
        main?.content.bar.beginRename(selectAll: false)
    }
    func goBack() { main?.goBack(nil) }
    func goForward() { main?.goForward(nil) }
    func setPlannerVisible(_ visible: Bool) { main?.content.showPlanner(visible) }

    func showPlanner(day: String) {
        guard let main, let d = LocalDate(day) else { return }
        main.content.showPlanner(true)
        PlannerController.of(main)?.show(day: d)
    }

    func setSidebarVisible(_ visible: Bool) {
        main?.split.splitViewItems.first?.animator().isCollapsed = !visible
    }

    func revealInSidebar(_ url: URL) {
        main?.split.splitViewItems.first?.animator().isCollapsed = false
        main?.sidebar.reveal(url)
    }

    func openVault(_ url: URL) { main?.openVault(url) }

    func movePath(_ from: URL, to: URL, updateLinks: Bool) throws {
        guard let main else { throw PluginAppError("no vault is open") }
        try main.move(from, to: to, updateLinks: updateLinks)
    }

    func trashPath(_ url: URL) throws {
        guard let main else { throw PluginAppError("no vault is open") }
        do {
            try main.moveToTrash(url)
        } catch let e as PluginAppError {
            throw e
        } catch {
            throw PluginAppError("couldn’t move to the Trash: \(error.localizedDescription)")
        }
    }

    func pluginChangedFiles(_ urls: [URL]) {
        for url in urls { main?.editor(for: url)?.syncWithDisk() }
        main?.editor.syncWithDisk()
        main?.requestRescan()
        AppServices.shared.vaultChanged()
    }

    // MARK: Editor

    func applyEdits(_ edits: [PluginTextEdit], reveal: Bool) -> Bool {
        guard let e = editor, e.url != nil, !(e.sync?.readOnly ?? false) else { return false }
        return e.apply(edits.map { TextEdit($0.range, $0.text) }, scroll: reveal)
    }

    func replaceEditorText(_ text: String) -> Bool {
        guard let e = editor, e.url != nil, !(e.sync?.readOnly ?? false) else { return false }
        e.applyAnywhere(text)
        return true
    }

    func setEditorSelection(anchor: Int, head: Int, reveal: Bool) {
        guard let tv = editor?.textView else { return }
        tv.select(Selection(anchor, head))
        if reveal { tv.scrollRangeToVisible(tv.selectedRange()) }
    }

    func scrollEditor(toOffset offset: Int, center: Bool) {
        guard let tv = editor?.textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let len = (tv.string as NSString).length
        let r = NSRange(location: min(max(offset, 0), len), length: 0)
        guard center else { return tv.scrollRangeToVisible(r) }
        let g = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: g, in: tc)
        let visible = tv.visibleRect
        tv.scroll(NSPoint(x: 0, y: max(rect.midY + tv.textContainerOrigin.y - visible.height / 2, 0)))
    }

    func focusEditor() {
        main?.content.showPlanner(false)
        if let tv = editor?.textView { tv.window?.makeFirstResponder(tv) }
    }

    func saveNote() { editor?.saveNow() }

    // MARK: UI

    func showNotice(_ message: String, timeout: TimeInterval) {
        main?.notice(message, timeout: timeout)
    }

    func pick(_ items: [PluginPickItem], placeholder: String, selected: Int) async -> Int? {
        guard let main else { return nil }
        return await withCheckedContinuation { c in
            main.content.showPlanner(false)
            main.content.showSwitcher(.pick(items: items.map { .init(title: $0.title, detail: $0.detail.isEmpty ? nil : $0.detail) },
                                             placeholder: placeholder, selected: selected, answer: { c.resume(returning: $0) }))
        }
    }

    func prompt(title: String?, placeholder: String, value: String?) async -> String? {
        guard let main else { return nil }
        return await withCheckedContinuation { c in
            main.content.showPlanner(false)
            main.content.showSwitcher(.prompt(title: title, value: value ?? "", placeholder: placeholder, answer: { c.resume(returning: $0) }))
        }
    }

    func confirm(_ confirmation: PluginConfirmation) async -> Bool {
        guard let window = main?.window else { return false }
        let alert = NSAlert()
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message ?? ""
        let ok = alert.addButton(withTitle: confirmation.confirm)
        ok.hasDestructiveAction = confirmation.destructive
        alert.addButton(withTitle: confirmation.cancel)
        return await withCheckedContinuation { c in
            alert.beginSheetModal(for: window) { response in c.resume(returning: response == .alertFirstButtonReturn) }
        }
    }

    // MARK: Commands

    func command(_ p: PluginCommand) -> Command {
        var c = Command(id: p.id, name: p.name, category: p.pluginName, defaults: p.hotkeys, context: p.when.context, plugin: p.plugin)
        c.palette = !p.hidden
        c.when = CommandWhen(rawValue: p.when.rawValue) ?? .always
        c.menus = p.menus.map { MenuPlacement(menu: $0.menu, group: $0.group) }
        c.enabled = p.enabled
        c.checked = p.checked
        c.hidden = p.hidden
        return c
    }

    func addPluginCommand(_ command: PluginCommand) {
        registry.addPluginCommand(self.command(command))
    }

    func updatePluginCommand(_ command: PluginCommand) {
        let c = self.command(command)
        registry.updatePluginCommand(command.id) { $0 = c }
    }

    func removePluginCommand(_ id: String) {
        registry.removePluginCommand(id)
    }

    func removePluginCommands(plugin: String) {
        registry.removePlugin(plugin)
    }

    func runBuiltinCommand(_ id: String) -> Bool {
        guard let c = registry.command(id), !c.isPlugin else { return false }
        return registry.run(id, source: .api)
    }

    var commandInfos: [PluginCommandInfo] {
        registry.commands.map { c in
            PluginCommandInfo(id: c.id, name: c.name, owner: c.plugin ?? "konijn", hotkeys: registry.hotkeys(c.id), when: c.when.rawValue)
        }
    }

    var activeShortcuts: [PluginShortcut] {
        registry.bindings.filter(\.active).map { b in
            PluginShortcut(keys: b.keys, command: b.command, context: registry.command(b.command)?.context ?? "")
        }
    }

    // MARK: System

    func openExternalURL(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func readClipboard() -> String {
        NSPasteboard.general.string(forType: .string) ?? ""
    }

    func writeClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
#endif
