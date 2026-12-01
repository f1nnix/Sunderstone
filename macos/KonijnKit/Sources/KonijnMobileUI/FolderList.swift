#if os(iOS)
// One folder of the vault in the list: its folders, then its notes, as the
// core's sidebar orders them. A tap on a folder goes into it, on its own
// screen (Back, or a swipe from the edge, goes up one); a tap on a note
// opens it. The screen's search finds notes under its folder (a button
// widens it to every note), by name or in the text (the scope bar: Titles,
// Full Text), with the notes opened last before anything is typed. The
// core searches (`Core.searchNotes`, the engine of the Mac's ⌘O).

import SwiftUI
import KonijnRust

/// A folder's screen in the list's navigation stack.
struct FolderRoute: Hashable {
    /// Vault-relative.
    let path: String
}

/// What the list's search looks in.
enum SearchMode: Hashable {
    case titles, fullText
}

struct FolderList: View {
    @Bindable var store: MobileStore
    /// Vault-relative; "": the vault.
    let folder: String
    @State private var query = ""
    @State private var searching = false
    @State private var mode: SearchMode = .titles
    /// In a folder: every note instead of the folder's.
    @State private var everywhere = false
    @State private var hits: [NoteHit] = []

    var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    var top: Bool { folder.isEmpty }
    var name: String { top ? (store.snapshot.vault?.name ?? "Konijn") : (folder as NSString).lastPathComponent }
    var showingResults: Bool { searching || !query.isEmpty }

    /// What the search depends on: a new search when it changes.
    struct SearchKey: Equatable {
        var shown: Bool
        var query: String
        var mode: SearchMode
        var everywhere: Bool
        var version: UInt64
    }

    var key: SearchKey {
        SearchKey(shown: showingResults, query: query, mode: mode, everywhere: everywhere, version: store.snapshot.searchVersion)
    }

    var body: some View {
        List(selection: selection) {
            if top, store.vaults.downloading > 0 {
                // A vault new to this device: iCloud is still sending notes.
                Label("Downloading ^[\(store.vaults.downloading) note](inflect: true)…", systemImage: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary)
            }
            if showingResults {
                results
            } else {
                ForEach(store.children(of: folder)) { node in
                    if node.folder {
                        NavigationLink(value: FolderRoute(path: node.path)) {
                            Label(node.name, systemImage: "folder")
                        }
                        .contextMenu { FolderMenus(store: store).folderMenu(node.path) }
                    } else {
                        Text(node.name)
                            .tag(node.path)
                            .contextMenu { FolderMenus(store: store).noteMenu(node.path) }
                            .swipeActions { FolderMenus(store: store).trashButton(node.path) }
                    }
                }
            }
        }
        // Every folder's screen as the top one (iPad: the sidebar's look).
        .modifier(ListLook(phone: phone))
        .overlay { overlay }
        .searchable(text: $query, isPresented: $searching,
                    placement: phone ? .automatic : .navigationBarDrawer(displayMode: .always),
                    prompt: top ? "Notes" : "Search in \(name)")
        .searchScopes($mode, activation: .onSearchPresentation) {
            Text("Titles").tag(SearchMode.titles)
            Text("Full Text").tag(SearchMode.fullText)
        }
        .searchToolbarBehavior(.minimize)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onChange(of: key, initial: true) { search() }
        // A note opened from the search ends it (an open search would keep
        // sheets such as the palette from showing).
        .onChange(of: store.note.notePath) { if store.compactColumn == .detail { searching = false } }
        // A search put away takes its words with it (no results left over
        // under a closed field).
        .onChange(of: searching) { if !searching { query = "" } }
        // The bar's Search under a note (iPhone): the screen on top searches.
        .onChange(of: store.searchAsked) {
            guard store.searchAsked, (store.folderPath.last?.path ?? "") == folder else { return }
            store.searchAsked = false
            searching = true
        }
        .navigationTitle(name)
        .toolbar { toolbar }
        .refreshable { store.send(.activated) }
    }

    /// The list's selection: the window's note; a tap opens one.
    var selection: Binding<String?> {
        Binding {
            phone && store.compactColumn == .sidebar ? nil : store.note.notePath
        } set: { path in
            if let path { store.open(path) }
        }
    }

    func search() {
        guard showingResults else {
            hits = []
            return
        }
        let scope = top || everywhere ? nil : folder
        hits = store.core.searchNotes(query: query, folder: scope, fullText: mode == .fullText, limit: 60)
    }

    // MARK: Results

    @ViewBuilder var results: some View {
        Section {
            ForEach(hits, id: \.path) { hit in
                Button {
                    store.open(hit.path, line: hit.line)
                } label: {
                    HitRow(hit: hit, showFolder: hit.folder != (top || everywhere ? nil : folder))
                }
                .tint(.primary)
                .contextMenu { FolderMenus(store: store).noteMenu(hit.path) }
                .swipeActions { FolderMenus(store: store).trashButton(hit.path) }
            }
        } header: {
            if query.isEmpty || !top {
                HStack {
                    Text(query.isEmpty ? "Recent" : everywhere ? "All Notes" : "In \(name)")
                    Spacer()
                    if !top {
                        Button(everywhere ? "Only in \(name)" : "All Notes") { everywhere.toggle() }
                            .font(.subheadline)
                            .textCase(nil)
                    }
                }
            }
        }
    }

    @ViewBuilder var overlay: some View {
        if showingResults, !query.isEmpty, hits.isEmpty {
            ContentUnavailableView.search(text: query)
        } else if !showingResults, store.children(of: folder).isEmpty, store.vaults.downloading == 0 {
            ContentUnavailableView {
                Label(top ? "No Notes" : "Empty Folder", systemImage: top ? "doc.text" : "folder")
            } description: {
                Text(top ? "This vault is empty." : "This folder has no notes.")
            } actions: {
                Button("New Note") { newNote() }
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("New Folder", systemImage: "folder.badge.plus") {
                    if top { store.run("file.new-folder") } else { store.send(.files(input: .newFolder(folder: folder))) }
                }
                Button("Daily Note…", systemImage: "calendar") { store.run("daily.pick") }
                Button("Commands", systemImage: "command") { store.run("file.command-palette") }
                Button("Settings…", systemImage: "gearshape") { store.sheet = .settings }
                Button("Customize Toolbar…", systemImage: "slider.horizontal.3") { store.sheet = .customizeBar }
                Divider()
                Button("Open Another Vault…", systemImage: "folder") { store.vaults.choose() }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
        // The user's bar (Customize Toolbar…). On iPhone its Search is the
        // system's search item, in its place; on iPad the field stays at
        // the top of the list and Search puts the cursor in it.
        let actions = store.bar.shown(store.barActions(), id: \.id)
        let search = phone ? actions.firstIndex { $0.id == "list.search" } : nil
        let before = search.map { Array(actions[..<$0]) } ?? actions
        let after = search.map { Array(actions[($0 + 1)...]) } ?? []
        ToolbarItemGroup(placement: .bottomBar) {
            ForEach(before) { barButton($0) }
        }
        if search != nil {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
        ToolbarItemGroup(placement: .bottomBar) {
            ForEach(after) { barButton($0) }
        }
    }

    /// A bar button: Search, New Note and New Folder act on this screen
    /// (its search; this folder), the rest as the palette runs them.
    func barButton(_ action: BarAction) -> some View {
        BarButton(store: store, action: action) {
            switch action.id {
            case "list.search": searching = true
            case "file.new-note": newNote()
            case "file.new-folder":
                if top { store.run("file.new-folder") } else { store.send(.files(input: .newFolder(folder: folder))) }
            default: store.runBarAction(action)
            }
        }
    }

    /// A new note: in this folder; at the top where the settings say.
    func newNote() {
        if top {
            store.run("file.new-note")
        } else {
            store.flush()
            store.expectNote()
            store.send(.files(input: .newNote(folder: folder)))
        }
    }
}

/// The context menus of the list's rows.
@MainActor
struct FolderMenus {
    let store: MobileStore

    @ViewBuilder func noteMenu(_ path: String) -> some View {
        Button("Rename…", systemImage: "pencil") { store.renaming = .init(target: .file(path: path), name: Self.name(of: path)) }
        Button("Add to Panes", systemImage: "rectangle.stack.badge.plus") {
            store.flush()
            store.send(.files(input: .addToPanes(path: path)))
        }
        if let root = store.snapshot.vault?.root {
            ShareLink(item: URL(filePath: root).appending(path: path))
        }
        Divider()
        trashButton(path)
    }

    @ViewBuilder func folderMenu(_ path: String) -> some View {
        Button("New Note", systemImage: "square.and.pencil") {
            store.flush()
            store.expectNote()
            store.send(.files(input: .newNote(folder: path)))
        }
        Button("New Folder", systemImage: "folder.badge.plus") { store.send(.files(input: .newFolder(folder: path))) }
        Divider()
        Button("Rename…", systemImage: "pencil") { store.renaming = .init(target: .file(path: path), name: Self.name(of: path)) }
        trashButton(path)
    }

    func trashButton(_ path: String) -> some View {
        Button("Move to Trash", systemImage: "trash", role: .destructive) {
            store.flush()
            store.send(.files(input: .trash(path: path)))
        }
    }

    static func name(of path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.lowercased().hasSuffix(".md") ? String(last.dropLast(3)) : last
    }
}

/// The list's look: cards on the iPhone, the sidebar's on the iPad.
struct ListLook: ViewModifier {
    let phone: Bool

    func body(content: Content) -> some View {
        if phone {
            content.listStyle(.insetGrouped)
        } else {
            content.listStyle(.sidebar)
        }
    }
}

/// A note the search found: its name (what matched in bold), the line with
/// the words (full text), its folder.
struct HitRow: View {
    let hit: NoteHit
    var showFolder = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(marked(hit.name, hit.nameMarks)).foregroundStyle(.primary)
            if let line = hit.snippet {
                Text(marked(line, hit.snippetMarks))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if showFolder, let folder = hit.folder {
                Text(folder).font(.footnote).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// `text` with the runs `marks` (UTF-16) in bold, in the primary colour.
func marked(_ text: String, _ marks: [TextMark]) -> AttributedString {
    var a = AttributedString(text)
    let units = text.utf16
    for m in marks {
        guard Int(m.start) + Int(m.length) <= units.count else { continue }
        let start = units.index(units.startIndex, offsetBy: Int(m.start))
        let end = units.index(start, offsetBy: Int(m.length))
        if let r = Range(start..<end, in: a) {
            a[r].inlinePresentationIntent = .stronglyEmphasized
            a[r].foregroundColor = .primary
        }
    }
    return a
}
#endif
