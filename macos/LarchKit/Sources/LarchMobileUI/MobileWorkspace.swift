#if os(iOS)
// The iOS app's state: the vault, the open note, Back and Forward, the one
// editor, and what the app's commands do — from the palette, the lists'
// menus, keyboard shortcuts and the iPad menu bar alike.

public import Foundation
public import Observation
public import LarchCore
public import LarchEditor
import UIKit

@MainActor @Observable
public final class MobileWorkspace {
    public let vault = MobileVault()
    /// The open note.
    public var selection: URL? {
        didSet {
            if let selection, !navigating { history.record(selection) }
        }
    }
    @ObservationIgnored public let editor = MobileEditorController()
    /// The keyboard is up in the note.
    public internal(set) var editing = false

    public enum Sheet: String, Identifiable {
        case palette, quickOpen
        public var id: String { rawValue }
    }
    public var sheet: Sheet?
    /// A note or folder being renamed from a list or the palette.
    public var renaming: URL?
    /// Commands run lately, most recent first (the palette shows them first).
    public private(set) var recent: [String] = []
    private(set) var history = NoteHistory()
    private var navigating = false
    /// The palette was opened from the note with the keyboard up: it offers
    /// the editor's commands too.
    private(set) var paletteFromEditor = false

    public init() {
        editor.onEditingChanged = { [weak self] in self?.editing = $0 }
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
        if Settings.load().newNoteLocation == "current", let note = selection { return note.deletingLastPathComponent() }
        return root
    }

    /// A new note, open with the keyboard up.
    public func newNote(in folder: URL? = nil) {
        guard let dir = folder ?? newItemFolder(), let url = vault.createNote(in: dir) else { return }
        selection = url
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            editor.textView?.becomeFirstResponder()
        }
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
        let open = selection.map { affects(url, $0) } ?? false
        if open { editor.saveNow() }
        guard vault.trash(url) else { return }
        history.remove(url)
        if open {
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
        var run: () -> Void
        public var title: String { "\(category): \(name)" }
    }

    /// What the palette offers now.
    func paletteCommands() -> [PaletteCommand] {
        var out: [PaletteCommand] = []
        let note = selection
        func app(_ id: String, when: Bool = true, _ run: @escaping () -> Void) {
            guard when, let s = AppCommands.spec(id) else { return }
            let key = s.defaults.first.flatMap { KeyStroke(parsing: $0)?.display }
            out.append(PaletteCommand(id: id, name: s.name, category: s.category, shortcut: key, run: run))
        }
        app("file.new-note") { [weak self] in self?.newNote() }
        app("file.new-folder") { [weak self] in self?.newFolder() }
        app("file.open-note") { [weak self] in self?.showQuickOpen() }
        app("file.rename", when: note != nil) { [weak self] in self?.renaming = note }
        app("file.move-to-trash", when: note != nil) { [weak self] in if let note { self?.trash(note) } }
        app("edit.find", when: note != nil) { [weak self] in self?.editor.showFind() }
        app("go.back", when: canGoBack) { [weak self] in self?.goBack() }
        app("go.forward", when: canGoForward) { [weak self] in self?.goForward() }
        if note != nil, paletteFromEditor {
            let inTable = editor.model.inTable
            for c in EditorCommands.all where !c.inTable || inTable {
                out.append(PaletteCommand(id: c.id, name: c.name, category: c.category, shortcut: editor.shortcut(c.id)) { [weak self] in
                    self?.editor.textView?.becomeFirstResponder()
                    self?.editor.run(c.id)
                })
            }
        }
        return out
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
        afterSheet = c.run
        sheet = nil
    }

    /// The sheet has gone (its onDismiss).
    func sheetDismissed() {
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
