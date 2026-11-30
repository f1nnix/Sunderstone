#if os(iOS)
// The active window's note in the editor, on the core's editor protocol
// (konijn-ffi `EditorInput`), as the Mac's NoteContentViewController does:
// when the window's note id is new, the editor loads `note_text`; when only
// the version grew, `Load` replaces the text and `Edit` applies
// `note_edits` if they apply to what the editor has (the version it last
// loaded, applied or handed over with is the edits' `edits_from`, and it
// hasn't changed since), else the editor hands its text over with the
// version it derives from and the core merges and answers with a new
// version. The text is handed over on autosave (600 ms), before anything
// that may show another note, and when the app leaves the foreground.

import Foundation
import UIKit
import KonijnRust
import KonijnCore
import KonijnEditor

@MainActor
final class NoteController: MobileEditorDelegate {
    unowned let store: MobileStore
    let editor = MobileEditorController()
    /// The window, the note the editor shows, the version its text derives
    /// from (the last loaded or applied) and the last version seen.
    private(set) var windowID: UInt64?
    private(set) var noteID: UInt64?
    private(set) var notePath: String?
    private var seenVersion: UInt64 = 0
    private var observedVersion: UInt64 = 0
    /// The selection as last told to the core (`Select`), and the debounce.
    private var sentSelection: (note: UInt64, anchor: UInt32, head: UInt32)?
    private var selectionTimer: Timer?
    /// The core's focus last applied (`WindowSnapshot.focus_serial`).
    private var appliedFocus: UInt64 = 0

    init(store: MobileStore) {
        self.store = store
        editor.delegate = self
        editor.resolver = store.links
        editor.completions = { [unowned store] q in store.core.completeLinks(query: q, limit: 8).map(\.name) }
        // Contents follows the text.
        NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: editor.session.storage, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.editor.session.storage.editedMask.contains(.editedCharacters) else { return }
                self.store.noteTextChanged()
            }
        }
    }

    /// The window as the core has it now.
    func apply(_ ws: WindowSnapshot?) {
        windowID = ws?.id
        guard let note = ws?.note else {
            if noteID != nil {
                noteID = nil
                notePath = nil
                selectionTimer?.invalidate()
                sentSelection = nil
                editor.load("", url: nil)
                editor.readOnly = false
                store.focusPath = []
            }
            return
        }
        let url = URL(filePath: note.absPath)
        notePath = note.path
        if note.id != noteID {
            noteID = note.id
            seenVersion = note.version
            observedVersion = note.version
            editor.readOnly = note.readOnly
            editor.load(store.core.noteText(note: note.id) ?? "", url: url, caret: note.caret.map(Int.init))
            sendSelection()
            appliedFocus = 0
        } else {
            // Renamed or moved.
            if editor.url != url { editor.url = url }
            editor.readOnly = note.readOnly
            if note.version != observedVersion { versionMoved(note) }
        }
        // The block the core says the window focuses (Back, a link).
        if let ws, ws.focusSerial != appliedFocus {
            appliedFocus = ws.focusSerial
            editor.applyFocus(line: ws.focusLine.map(Int.init), text: ws.focusText)
            updateFocusPath()
        }
    }

    private func versionMoved(_ note: NoteSnapshot) {
        observedVersion = note.version
        switch note.kind {
        case .load:
            editor.load(store.core.noteText(note: note.id) ?? "", url: URL(filePath: note.absPath), caret: note.caret.map(Int.init))
            seenVersion = note.version
            sendSelection()
        case .edit:
            if seenVersion == note.editsFrom, !editor.isDirty {
                let edits = store.core.noteEdits(note: note.id).map { TextEdit(Int($0.start)..<Int($0.end), $0.text) }
                editor.applyCoreEdits(edits, caret: note.caret.map(Int.init))
                seenVersion = note.version
                store.send(.editor(note: note.id, input: .applied(version: note.version)))
            } else {
                // The edits are for a text the editor no longer has: hand
                // ours over; the core merges and sends a new version.
                handOver(note.id)
            }
        }
    }

    /// Hand the editor's text over if it changed.
    func flush() {
        guard let id = noteID, editor.isDirty else { return }
        handOver(id)
    }

    private func handOver(_ id: UInt64) {
        store.send(.editor(note: id, input: .textChanged(text: editor.noteText, seen: seenVersion)))
        editor.markSynced()
    }

    /// A core command on the editor's text and selection (Extract to
    /// Block, Schedule Today…): the text goes with it.
    func runInEditor(_ command: String) -> Bool {
        guard let id = noteID, editor.isViewLoaded else { return false }
        let r = editor.textView.selectedRange
        store.send(.editor(note: id, input: .run(command: command, text: editor.noteText, seen: seenVersion,
                                                 anchor: UInt32(r.location), head: UInt32(NSMaxRange(r)))))
        editor.markSynced()
        return true
    }

    /// The selection settled (or a note was shown): the core keeps it.
    func sendSelection() {
        selectionTimer?.invalidate()
        selectionTimer = nil
        guard let id = noteID, editor.isViewLoaded else { return }
        let r = editor.textView.selectedRange
        guard r.location != NSNotFound else { return }
        let anchor = UInt32(r.location), head = UInt32(NSMaxRange(r))
        if let s = sentSelection, s.note == id, s.anchor == anchor, s.head == head { return }
        sentSelection = (id, anchor, head)
        store.send(.editor(note: id, input: .select(anchor: anchor, head: head)))
    }

    // MARK: - MobileEditorDelegate

    func editor(_ editor: MobileEditorController, open link: LinkTarget.Kind) {
        store.openLink(link)
    }

    func editorWantsSave(_ editor: MobileEditorController) {
        flush()
    }

    /// The core hears at once that the editor has text it hasn't got (a
    /// file deleted before the autosave then keeps the note open). A turn
    /// later: a core edit being applied marks the editor synced by then.
    func editorBecameDirty(_ editor: MobileEditorController) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let id = self.noteID, self.editor.isDirty else { return }
                self.store.send(.editor(note: id, input: .edited))
            }
        }
    }

    func editorSelectionChanged(_ editor: MobileEditorController) {
        if store.editing { store.updateFocus() }
        selectionTimer?.invalidate()
        selectionTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendSelection() }
        }
    }

    func editor(_ editor: MobileEditorController, editing: Bool) {
        store.editing = editing
        store.updateFocus()
    }

    /// The user focused a block (or the whole note): the core records it
    /// (Back returns), the bar shows its path.
    func editorFocusChanged(_ editor: MobileEditorController) {
        if let w = windowID {
            let anchor = editor.focusAnchor
            store.send(.window(window: w, input: .focus(line: anchor.map { UInt32($0.line) }, text: anchor?.text ?? "")))
        }
        updateFocusPath()
    }

    func updateFocusPath() {
        let path = editor.focusPath
        let title = store.activeWindow?.note?.title ?? ""
        let crumbs = path.isEmpty ? [] : [FocusCrumb(line: nil, title: title)] + path.map { FocusCrumb(line: $0.line, title: $0.title) }
        if crumbs != store.focusPath { store.focusPath = crumbs }
    }
}
#endif
