#if os(iOS)
// The inspector: the panes agents write into `.konijn/panes` folders
// (konijn-app panes.rs), shown beside the note on iPad (the inspector
// column) and in a sheet on iPhone: the active window's, in the core's
// order (the vault's, and those of the folders its note is in), then the
// note's Contents (its headings; a tap takes the note there) and Properties
// (its front matter, edited there; the note hides it). Agents don't
// run on the phone; what they wrote on the Mac comes with the vault.
//
// As on the Mac, each is a tab: a row of them (a symbol and the title)
// over the chosen one (`MobileStore.chosenTab`; when it goes, the tab in
// its place). A long press on a tab gives its pane's menu, as does the
// pane's header (its symbol and title, a pin when pinned, the menu) over
// its composed document in the note's own editor, embedded
// (`MobileEditorController(embedded:)`: Live Preview, as tall as its
// text). Embeds, the parts that come from notes, edit those notes: a tap
// on a checkbox goes at once as exact edits of the shown version
// (`PaneInput.edit`); typing is handed over as the whole text 600 ms after
// it stops, and on choosing another tab. When the pane's version moves:
// the same text is only recorded; with nothing unsent the core's text
// replaces ours; with something unsent ours goes over, with the version it
// comes from, and the core merges. A run's pane (an agent's on the Mac) is
// read-only.

import SwiftUI
import UIKit
import KonijnRust
import KonijnCore
import KonijnEditor

/// A tab of the inspector: a pane, or Contents.
enum InspectorTab: Hashable {
    case pane(UInt64)
    case contents
    case properties
}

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

    // MARK: - The core's pane

    func apply(_ p: PaneItem) {
        item = p
        editor.url = URL(filePath: p.absPath)
        editor.readOnly = p.readOnly
        if p.ready, p.version != shownVersion { versionMoved() }
    }

    private func versionMoved() {
        guard let doc = store.core.paneDocument(pane: paneID) else { return }
        if shownVersion == 0 {
            adopt(doc)
            replacing = true
            editor.load(doc.text, url: URL(filePath: item.absPath), caret: 0)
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

/// The active window's inspector: its tabs over the chosen one.
struct PanesView: View {
    let store: MobileStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let tabs = store.windowTabs
        let shown = store.shownTab
        NavigationStack {
            ScrollView {
                switch shown {
                case let .pane(id)?:
                    if let s = store.section(id) {
                        PaneSectionView(section: s)
                            .padding(.bottom, 16)
                    }
                case .contents?:
                    ContentsView(store: store)
                        .padding(.bottom, 16)
                case .properties?:
                    PropertiesView(store: store)
                        .padding(.bottom, 16)
                case nil:
                    EmptyView()
                }
            }
            // Each tab from its top.
            .id(shown)
            .safeAreaBar(edge: .top) {
                if !tabs.isEmpty {
                    PaneTabs(store: store, tabs: tabs, chosen: shown)
                }
            }
            .overlay {
                if tabs.isEmpty {
                    ContentUnavailableView("No Panes", systemImage: "rectangle.stack",
                                           description: Text("Agents put panes in a folder’s .konijn/panes."))
                }
            }
            .navigationTitle("Inspector")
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

/// The tabs: a row of buttons (the pane's symbol and title, or Contents),
/// scrolled sideways when they don't fit, the chosen one tinted.
struct PaneTabs: View {
    let store: MobileStore
    let tabs: [InspectorTab]
    let chosen: InspectorTab?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(tabs, id: \.self) { t in
                        tab(t).id(t)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .onAppear { if let chosen { proxy.scrollTo(chosen, anchor: .center) } }
            .onChange(of: chosen) {
                guard let chosen else { return }
                withAnimation(.snappy) { proxy.scrollTo(chosen, anchor: .center) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }

    @ViewBuilder func tab(_ t: InspectorTab) -> some View {
        let on = t == chosen
        let pane: PaneItem? = if case let .pane(id) = t { store.panesByID[id] } else { nil }
        Button {
            store.choose(t)
        } label: {
            Label {
                Text(pane?.title ?? (t == .properties ? "Properties" : "Contents")).lineLimit(1).frame(maxWidth: 180)
            } icon: {
                Image(systemName: pane.map(PaneSectionView.symbol) ?? (t == .properties ? "list.bullet.rectangle" : "list.bullet.indent"))
            }
            .font(.subheadline.weight(on ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(on ? Color.accentColor.opacity(0.14) : .clear, in: .capsule)
            .foregroundStyle(on ? Color.accentColor : Color.secondary)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let pane, let s = store.section(pane.id) { PaneMenu(section: s) }
            if t == .properties {
                Button(store.frontmatterShown ? "Hide Front Matter in Note" : "Show Front Matter in Note", systemImage: "text.alignleft") {
                    store.toggleFrontmatter()
                }
            }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The note's headings, indented by level under the shallowest; a tap
/// takes the note there.
struct ContentsView: View {
    let store: MobileStore

    var body: some View {
        let headings = store.noteHeadings
        let top = headings.map(\.level).min() ?? 1
        LazyVStack(alignment: .leading, spacing: 0) {
            if headings.isEmpty {
                Text("No Headings")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            ForEach(headings, id: \.line) { h in
                let depth = h.level - top
                Button {
                    store.showHeading(h.line)
                } label: {
                    Text(h.title.isEmpty ? "Untitled" : h.title)
                        .font(depth == 0 ? .body.weight(.medium) : .body)
                        .foregroundStyle(h.title.isEmpty ? .tertiary : depth == 0 ? .primary : .secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 16 + CGFloat(depth) * 16)
                        .padding(.trailing, 16)
                        .padding(.vertical, 9)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(h.title.isEmpty ? "Untitled heading" : h.title)
            }
        }
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Contents")
    }
}

/// The note's properties (its front matter, which the note hides): a row
/// each, its name and its value — a switch for `true` / `false`, else a field
/// (a list as "a, b"), set on Return or when it lets go of the keyboard; a
/// long press removes one. Add Property names a new one.
struct PropertiesView: View {
    let store: MobileStore
    @State private var adding = false
    @State private var newName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let props = store.noteProperties
        LazyVStack(alignment: .leading, spacing: 0) {
            if props.isEmpty && !adding {
                Text("No Properties")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            ForEach(props, id: \.key) { p in
                PropertyRowView(store: store, property: p)
            }
            if adding {
                TextField("Name", text: $newName)
                    .focused($nameFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { finishAdding() }
                    .onChange(of: nameFocused) { if !nameFocused { finishAdding() } }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            Button("Add Property", systemImage: "plus") {
                adding = true
                nameFocused = true
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Properties")
    }

    private func finishAdding() {
        guard adding else { return }
        adding = false
        let name = newName
        newName = ""
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { store.addProperty(name) }
    }
}

/// A property's row: its name, then a switch or a field.
struct PropertyRowView: View {
    let store: MobileStore
    let property: NoteProperty
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(property.key)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)
            switch property.value {
            case let .bool(on):
                Toggle(property.key, isOn: Binding(get: { on }, set: { store.setProperty(property, $0 ? "true" : "false") }))
                    .labelsHidden()
                Spacer(minLength: 0)
            default:
                TextField("Empty", text: $text)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onSubmit { store.setProperty(property, text) }
                    .onChange(of: focused) { if !focused { store.setProperty(property, text) } }
                    .accessibilityLabel(property.key)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .contentShape(.rect)
        .onAppear { text = property.shown }
        .onChange(of: property) { if !focused { text = property.shown } }
        .contextMenu {
            Button("Remove Property", systemImage: "trash", role: .destructive) { store.removeProperty(property) }
        }
    }
}

/// The chosen pane: its header over its document.
struct PaneSectionView: View {
    @Bindable var section: PaneSection

    static func symbol(_ p: PaneItem) -> String {
        p.icon ?? "doc.text"
    }

    var body: some View {
        let p = section.item
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: Self.symbol(p))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(p.title)
                    .font(.headline)
                    .lineLimit(2)
                if p.pinned {
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Pinned")
                }
                Spacer(minLength: 4)
                Menu {
                    PaneMenu(section: section)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .accessibilityLabel("\(p.title) actions")
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)
            PaneEditorView(editor: section.editor)
                .frame(height: max(section.height, 24))
                .accessibilityLabel(p.title)
        }
    }
}

/// A pane's menu (the Mac's): Pin, Open as Note, Move Left / Right, the
/// notes its embeds come from, Close Pane (its file to the Trash; not while
/// pinned).
struct PaneMenu: View {
    let section: PaneSection

    var body: some View {
        let p = section.item
        let store = section.store
        Button(p.pinned ? "Unpin" : "Pin", systemImage: p.pinned ? "pin.slash" : "pin") {
            store.send(.pane(pane: p.id, input: .pin(pinned: !p.pinned)))
        }
        Button("Open as Note", systemImage: "doc.text") {
            section.flush()
            store.showingPanes = false
            store.send(.pane(pane: p.id, input: .open(newWindow: false)))
        }
        Section {
            let left = store.paneNeighbour(of: p.id, after: false)
            let right = store.paneNeighbour(of: p.id, after: true)
            Button("Move Left", systemImage: "arrow.left") {
                if let left { store.send(.pane(pane: p.id, input: .move(target: left.id, after: false))) }
            }
            .disabled(left == nil)
            Button("Move Right", systemImage: "arrow.right") {
                if let right { store.send(.pane(pane: p.id, input: .move(target: right.id, after: true))) }
            }
            .disabled(right == nil)
        }
        let sources = section.sources
        if !sources.isEmpty {
            Section("From") {
                ForEach(sources, id: \.sourcePath) { e in
                    Button(e.title, systemImage: "arrow.up.forward.square") { section.openSource(e) }
                }
            }
        }
        Section {
            Button("Close Pane", systemImage: "trash", role: .destructive) {
                section.flush()
                store.send(.pane(pane: p.id, input: .close))
            }
            .disabled(p.pinned)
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
