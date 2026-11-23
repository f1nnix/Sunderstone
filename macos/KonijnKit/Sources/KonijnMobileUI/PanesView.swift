#if os(iOS)
// The panes agents write into `.konijn/panes` folders (konijn-app
// panes.rs), shown beside the note on iPad (the inspector column) and in a
// sheet on iPhone: the active window's, in the core's order (the vault's,
// and those of the folders its note is in). Agents don't run on the phone;
// what they wrote on the Mac comes with the vault.
//
// A section is a header (the pane's symbol and title, a pin when pinned,
// the chevron that folds it, a menu) over the pane's composed document in
// the note's own editor, embedded (`MobileEditorController(embedded:)`:
// Live Preview, as tall as its text). Embeds, the parts that come from
// notes, edit those notes: a tap on a checkbox goes at once as exact edits
// of the shown version (`PaneInput.edit`); typing is handed over as the
// whole text 600 ms after it stops. When the pane's version moves: the
// same text is only recorded; with nothing unsent the core's text replaces
// ours; with something unsent ours goes over, with the version it comes
// from, and the core merges. A run's pane (an agent's on the Mac) is
// read-only.

import SwiftUI
import UIKit
import KonijnRust
import KonijnCore
import KonijnEditor

@MainActor @Observable
final class PaneSection: MobileEditorDelegate {
    @ObservationIgnored unowned let store: MobileStore
    let paneID: UInt64
    private(set) var item: PaneItem
    @ObservationIgnored let editor = MobileEditorController(embedded: true)
    /// The editor's height for its width (the view gives it this).
    var height: CGFloat = 44
    /// The document version the editor's text derives from (0: none yet).
    @ObservationIgnored private(set) var shownVersion: UInt64 = 0
    /// The embeds where the text has them now (moved along with typing
    /// until the core's next version).
    @ObservationIgnored private(set) var embeds: [Embed] = []
    @ObservationIgnored private var replacing = false
    /// Collapsed as last asked, until the core agrees.
    private var pendingCollapsed: Bool?

    struct Embed: Equatable {
        var range: NSRange
        var link: String
        var sourcePath: String?
        var sourceLine: UInt32?
        var title: String
        var missing: Bool
        var readOnly: Bool

        init(_ e: PaneEmbed) {
            range = NSRange(location: Int(e.start), length: Int(e.end) - Int(e.start))
            link = e.link
            sourcePath = e.sourcePath
            sourceLine = e.sourceLine
            title = e.sourceTitle
            missing = e.missing
            readOnly = e.readOnly
        }
    }

    init(store: MobileStore, item: PaneItem) {
        self.store = store
        paneID = item.id
        self.item = item
        editor.delegate = self
        editor.settings = store.editorSettings
        editor.resolver = store.links
        editor.completions = { [unowned store] q in store.core.completeLinks(query: q, limit: 8).map(\.name) }
        editor.mayEdit = { [weak self] r in self?.mayEdit(r) ?? true }
        editor.onHeightChange = { [weak self] h in self?.height = h }
        editor.loadViewIfNeeded()
        NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: editor.session.storage, queue: nil) { [weak self] n in
            let (range, delta) = MainActor.assumeIsolated { () -> (NSRange, Int) in
                let ts = self?.editor.session.storage
                guard let ts, ts.editedMask.contains(.editedCharacters) else { return (NSRange(location: NSNotFound, length: 0), 0) }
                return (ts.editedRange, ts.changeInLength)
            }
            guard range.location != NSNotFound else { return }
            MainActor.assumeIsolated { self?.storageEdited(range, delta) }
        }
    }

    var collapsed: Bool { pendingCollapsed ?? item.collapsed }

    // MARK: - The core's pane

    func apply(_ p: PaneItem) {
        item = p
        editor.url = p.transient ? nil : URL(filePath: p.absPath)
        editor.readOnly = p.readOnly
        if let pending = pendingCollapsed, pending == p.collapsed { pendingCollapsed = nil }
        if p.ready, p.version != shownVersion { versionMoved() }
    }

    private func versionMoved() {
        guard let doc = store.core.paneDocument(pane: paneID) else { return }
        if shownVersion == 0 {
            adopt(doc)
            replacing = true
            editor.load(doc.text, url: item.transient ? nil : URL(filePath: item.absPath), caret: 0)
            replacing = false
            shownVersion = doc.version
        } else if editor.noteText == doc.text {
            shownVersion = doc.version
            adopt(doc)
            editor.markSynced()
        } else if !editor.isDirty {
            adopt(doc)
            replacing = true
            editor.applyAnywhere(doc.text)
            replacing = false
            editor.markSynced()
            shownVersion = doc.version
        } else {
            // Typed meanwhile: ours goes over, from the version it started
            // on; the core merges and answers with a new version.
            store.send(.pane(pane: paneID, input: .textChanged(text: editor.noteText, seen: shownVersion)))
            editor.markSynced()
        }
    }

    private func adopt(_ doc: PaneDocument) {
        embeds = doc.embeds.map(Embed.init)
        editor.missingEmbeds = Set(embeds.filter(\.missing).map(\.link))
    }

    /// Hand the typing over, if any.
    func flush() {
        guard shownVersion != 0, editor.isDirty else { return }
        store.send(.pane(pane: paneID, input: .textChanged(text: editor.noteText, seen: shownVersion)))
        editor.markSynced()
    }

    func setCollapsed(_ c: Bool) {
        flush()
        pendingCollapsed = c
        store.send(.pane(pane: paneID, input: .setCollapsed(collapsed: c)))
    }

    // MARK: - Embeds

    /// Typing moves the embeds after it; typing in one grows it.
    private func storageEdited(_ r: NSRange, _ delta: Int) {
        guard !replacing else { return }
        let start = r.location, newEnd = NSMaxRange(r), oldEnd = newEnd - delta
        func mapStart(_ p: Int) -> Int { p <= start ? p : p >= oldEnd ? p + delta : newEnd }
        func mapEnd(_ p: Int) -> Int { p < start ? p : p >= oldEnd ? p + delta : start }
        embeds = embeds.map { e in
            var e = e
            let s = mapStart(e.range.location), end = max(mapEnd(NSMaxRange(e.range)), s)
            e.range = NSRange(location: s, length: end - s)
            return e
        }
    }

    /// The user may change `r`: not in a read-only embed, not across an
    /// embed's edge (the core would turn that down).
    private func mayEdit(_ r: NSRange) -> Bool {
        if item.readOnly { return false }
        for e in embeds {
            let inside = e.range.location <= r.location && NSMaxRange(r) <= NSMaxRange(e.range)
            let interior = NSRange(location: e.range.location + 1, length: max(e.range.length - 1, 0))
            if r.length > 0, !inside, NSIntersectionRange(r, interior).length > 0 { return false }
            if e.readOnly, inside || NSIntersectionRange(r, e.range).length > 0 { return false }
        }
        return true
    }

    /// The notes the embeds come from, for the menu.
    var sources: [Embed] {
        var seen: Set<String> = []
        return embeds.filter { !$0.missing && $0.sourcePath != nil && seen.insert($0.sourcePath!).inserted }
    }

    /// Open the note an embed comes from, at its line.
    func openSource(_ e: Embed) {
        guard let path = e.sourcePath else { return }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        var url = "konijn://open?path=" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
        if let line = e.sourceLine { url += "&line=\(line)" }
        store.showingPanes = false
        store.openURL(URL(string: url))
    }

    // MARK: - MobileEditorDelegate

    func editor(_ editor: MobileEditorController, open link: LinkTarget.Kind) {
        flush()
        if case .note = link { store.showingPanes = false }
        store.openLink(link)
    }

    func editorWantsSave(_ editor: MobileEditorController) {
        flush()
    }

    /// A checkbox: at once, as exact edits of the version shown.
    func editor(_ editor: MobileEditorController, clicked edits: [TextEdit], clean: Bool) {
        guard shownVersion != 0 else { return }
        if clean {
            let e = edits.map { NoteEdit(start: UInt32($0.range.lowerBound), end: UInt32($0.range.upperBound), text: $0.text) }
            store.send(.pane(pane: paneID, input: .edit(seen: shownVersion, edits: e)))
            editor.markSynced()
        } else {
            flush()
        }
    }
}

/// The active window's panes.
struct PanesView: View {
    let store: MobileStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let panes = store.windowPanes
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(panes, id: \.id) { p in
                        if let s = store.section(p.id) {
                            PaneSectionView(section: s)
                            if p.id != panes.last?.id { Divider().padding(.horizontal, 16) }
                        }
                    }
                }
                .padding(.bottom, 16)
            }
            .overlay {
                if panes.isEmpty {
                    ContentUnavailableView("No Panes", systemImage: "rectangle.stack",
                                           description: Text("Agents put panes in a folder’s .konijn/panes."))
                }
            }
            .navigationTitle("Panes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") { dismiss() }
                    }
                }
            }
        }
    }
}

/// A pane: its header over its document.
struct PaneSectionView: View {
    @Bindable var section: PaneSection

    var body: some View {
        let p = section.item
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: p.icon ?? (p.transient ? "sparkles" : "doc.text"))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(p.title)
                    .font(.headline)
                    .lineLimit(1)
                if p.pinned {
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Pinned")
                }
                Spacer(minLength: 4)
                Menu {
                    if !p.transient {
                        Button(p.pinned ? "Unpin" : "Pin", systemImage: p.pinned ? "pin.slash" : "pin") {
                            section.store.send(.pane(pane: p.id, input: .pin(pinned: !p.pinned)))
                        }
                        Button("Open as Note", systemImage: "doc.text") {
                            section.flush()
                            section.store.showingPanes = false
                            section.store.send(.pane(pane: p.id, input: .open(newWindow: false)))
                        }
                    }
                    let sources = section.sources
                    if !sources.isEmpty {
                        Section("From") {
                            ForEach(sources, id: \.sourcePath) { e in
                                Button(e.title, systemImage: "arrow.up.forward.square") { section.openSource(e) }
                            }
                        }
                    }
                    if p.transient {
                        Button("Close", systemImage: "xmark", role: .destructive) {
                            section.store.send(.pane(pane: p.id, input: .close))
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .accessibilityLabel("\(p.title) actions")
                Button {
                    withAnimation(.snappy) { section.setCollapsed(!section.collapsed) }
                } label: {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(section.collapsed ? -90 : 0))
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .accessibilityLabel(section.collapsed ? "Expand \(p.title)" : "Collapse \(p.title)")
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)
            if !section.collapsed {
                PaneEditorView(editor: section.editor)
                    .frame(height: max(section.height, 24))
                    .accessibilityLabel(p.title)
            }
        }
    }
}

/// A pane's embedded editor.
struct PaneEditorView: UIViewControllerRepresentable {
    let editor: MobileEditorController

    func makeUIViewController(context: Context) -> MobileEditorController { editor }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {}
}
#endif
