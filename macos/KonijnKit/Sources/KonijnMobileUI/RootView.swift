#if os(iOS)
// The iOS app's window: the vault picker (VaultPicker), or the vault's notes
// (the core's sidebar tree) and the open note in the Live Preview editor,
// with the panes beside it (iPad) or in a sheet (iPhone). The list
// searches, makes notes and folders, renames, shares and trashes them; the
// note's title renames it and finds in it; Commands opens the palette.
// Everything goes to the core (MobileStore) and comes back in its snapshot.

public import SwiftUI
import KonijnRust
import KonijnCore
import KonijnEditor

public struct RootView: View {
    let store: MobileStore
    @Environment(\.scenePhase) private var phase

    public init(store: MobileStore) {
        self.store = store
    }

    /// `--name VALUE` from the command line.
    static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    public var body: some View {
        Group {
            if let editor = store.scenarioEditor {
                ScenarioEditor(editor: editor)
            } else if store.vaults.choosing || store.snapshot.vault == nil {
                VaultPicker(model: store.vaults)
            } else {
                NotesView(store: store)
            }
        }
        .onAppear { store.applyTheme() }
        .task {
            if store.scripted {
                await MobileScenarios.start(store)
                return
            }
            // Screenshots and checks: `--vault FOLDER` opens a folder as it
            // is, `--open-sample` the sample vault.
            if let path = Self.argument("--vault") {
                await store.vaults.open(.path(path), recent: false, note: Self.argument("--open"))
            } else if CommandLine.arguments.contains("--open-sample") {
                await store.vaults.openSample()
            } else {
                await store.vaults.reopen()
            }
            await Self.showForScreenshots(store)
        }
        .onChange(of: phase) {
            switch phase {
            case .active: store.becameActive()
            case .inactive, .background: store.leavingForeground()
            @unknown default: break
            }
        }
    }

    /// `--open NOTE` shows the note, `--edit` puts the caret in it,
    /// `--panes` shows the panes, `--sheet palette|quickOpen|settings` a sheet.
    static func showForScreenshots(_ store: MobileStore) async {
        guard store.snapshot.vault != nil else { return }
        if let note = argument("--open") { store.open(note) }
        try? await Task.sleep(for: .milliseconds(700))
        if CommandLine.arguments.contains("--edit") { store.note.editor.focus() }
        if CommandLine.arguments.contains("--panes") { store.showingPanes = true }
        switch argument("--sheet") {
        case "palette": store.run("file.command-palette")
        case "quickOpen": store.run("file.open-note")
        case "settings": store.sheet = .settings
        default: break
        }
    }
}

struct NotesView: View {
    @Bindable var store: MobileStore
    @State private var query = ""
    @State private var newName = ""

    var editor: MobileEditorController { store.note.editor }
    var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $store.compactColumn) {
            sidebar
        } detail: {
            detail
        }
        .inspector(isPresented: $store.showingPanes) {
            PanesView(store: store)
                .inspectorColumnWidth(min: 280, ideal: 340, max: 480)
        }
        .sheet(isPresented: Binding { store.snapshot.switcher != nil } set: { if !$0 { store.send(.switcher(input: .close)) } }) {
            SwitcherSheet(store: store)
        }
        .sheet(item: $store.sheet) { kind in
            switch kind {
            case .settings: MobileSettingsView(store: store)
            }
        }
        .alert(renameTitle, isPresented: Binding { store.renaming != nil } set: { if !$0 { cancelRename() } }) {
            TextField("Name", text: $newName)
                .autocorrectionDisabled()
            Button("Rename") { commitRename() }
            Button("Cancel", role: .cancel) { cancelRename() }
        }
        .onChange(of: store.renaming) { newName = store.renaming?.name ?? "" }
        // A note opened from the search ends it (an open search would keep
        // sheets such as the palette from showing).
        .onChange(of: store.note.notePath) { if store.compactColumn == .detail { store.searching = false } }
        .overlay(alignment: .top) {
            if let toast = store.toast {
                // Under the navigation bar, clear of the title.
                ToastView(text: toast.text, symbol: toast.symbol)
                    .padding(.top, 60)
                    .onTapGesture { store.dismissToast() }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.smooth, value: store.toast)
    }

    // MARK: The list

    var sidebar: some View {
        List(selection: selection) {
            if store.vaults.downloading > 0 {
                // A vault new to this device: iCloud is still sending notes.
                Label("Downloading ^[\(store.vaults.downloading) note](inflect: true)…", systemImage: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary)
            }
            if query.isEmpty {
                tree(store.outline)
            } else {
                ForEach(searchResults, id: \.path) { note in
                    SearchRow(name: note.name, folder: note.detail)
                        .tag(note.path)
                        .contextMenu { noteMenu(note.path) }
                        .swipeActions { trashButton(note.path) }
                }
            }
        }
        .overlay {
            if !query.isEmpty, searchResults.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if query.isEmpty, store.outline.isEmpty, store.vaults.downloading == 0 {
                ContentUnavailableView {
                    Label("No Notes", systemImage: "doc.text")
                } description: {
                    Text("This vault is empty.")
                } actions: {
                    Button("New Note") { store.send(.files(input: .newNote(folder: nil))) }
                }
            }
        }
        .searchable(text: $query, isPresented: $store.searching,
                    placement: phone ? .automatic : .navigationBarDrawer(displayMode: .always), prompt: "Notes")
        .searchToolbarBehavior(.minimize)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(store.snapshot.vault?.name ?? "Konijn")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Folder", systemImage: "folder.badge.plus") { store.run("file.new-folder") }
                    Button("Daily Note…", systemImage: "calendar") { store.run("daily.pick") }
                    Button("Commands", systemImage: "command") { store.run("file.command-palette") }
                    Button("Settings…", systemImage: "gearshape") { store.sheet = .settings }
                    Divider()
                    Button("Open Another Vault…", systemImage: "folder") { store.vaults.choose() }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Today’s Note", systemImage: "calendar.badge.clock") { store.run("daily.today") }
            }
            if phone {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("New Note", systemImage: "square.and.pencil") { store.run("file.new-note") }
            }
        }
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

    var searchResults: [LinkCompletion] {
        store.core.completeLinks(query: query, limit: 50)
    }

    /// The vault's tree. A folder opens and closes where it is, with a tap
    /// on its row: it is never selected, so never opened as a note.
    func tree(_ nodes: [OutlineNode]) -> AnyView {
        AnyView(ForEach(nodes) { node in
            if node.folder {
                DisclosureGroup(isExpanded: expanded(node.path)) {
                    tree(node.children)
                } label: {
                    Label(node.name, systemImage: "folder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture { withAnimation(.snappy) { toggle(node.path) } }
                        .selectionDisabled()
                        .contextMenu { folderMenu(node.path) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(isExpanded(node.path) ? "Closes the folder" : "Opens the folder")
                }
            } else {
                Text(node.name)
                    .tag(node.path)
                    .contextMenu { noteMenu(node.path) }
                    .swipeActions { trashButton(node.path) }
            }
        })
    }

    func isExpanded(_ path: String) -> Bool { store.rows[path]?.expanded ?? false }

    func expanded(_ path: String) -> Binding<Bool> {
        Binding { isExpanded(path) } set: { open in
            store.send(.sidebar(input: .setExpanded(path: path, expanded: open)))
        }
    }

    func toggle(_ path: String) {
        store.send(.sidebar(input: .setExpanded(path: path, expanded: !isExpanded(path))))
    }

    @ViewBuilder func noteMenu(_ path: String) -> some View {
        Button("Rename…", systemImage: "pencil") { store.renaming = .init(target: .file(path: path), name: name(of: path)) }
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
        Button("Rename…", systemImage: "pencil") { store.renaming = .init(target: .file(path: path), name: name(of: path)) }
        trashButton(path)
    }

    func trashButton(_ path: String) -> some View {
        Button("Move to Trash", systemImage: "trash", role: .destructive) {
            store.flush()
            store.send(.files(input: .trash(path: path)))
        }
    }

    func name(of path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.lowercased().hasSuffix(".md") ? String(last.dropLast(3)) : last
    }

    // MARK: Rename

    var renameTitle: String {
        if case .note = store.renaming?.target { return "Rename Note" }
        return "Rename"
    }

    func commitRename() {
        guard let r = store.renaming else { return }
        store.renaming = nil
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        store.flush()
        switch r.target {
        case let .note(window):
            if !name.isEmpty { store.send(.window(window: window, input: .renameNote(name: name))) }
        case let .row(path):
            if name.isEmpty { store.send(.sidebar(input: .cancelRename)) } else { store.send(.sidebar(input: .commitRename(path: path, name: name))) }
        case let .file(path):
            if !name.isEmpty { store.send(.files(input: .rename(path: path, name: name))) }
        }
    }

    func cancelRename() {
        guard let r = store.renaming else { return }
        store.renaming = nil
        if case .row = r.target { store.send(.sidebar(input: .cancelRename)) }
    }

    // MARK: The note

    @ViewBuilder var detail: some View {
        if let w = store.activeWindow, let note = w.note {
            VStack(spacing: 0) {
                if let b = note.banner {
                    BannerView(banner: b) { action in
                        store.flush()
                        store.send(.editor(note: note.id, input: .banner(action: action)))
                    }
                }
                if !store.focusPath.isEmpty {
                    FocusPathBar(path: store.focusPath) { line in store.note.editor.focus(line: line) }
                }
                NoteEditor(store: store)
            }
            .navigationTitle(title(w.id, note.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarRole(.editor)
            .toolbarTitleMenu {
                RenameButton()
                Button("Find in Note", systemImage: "magnifyingglass") { editor.showFind() }
                Button("Move to Trash", systemImage: "trash", role: .destructive) { store.run("file.move-to-trash") }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if !store.windowPanes.isEmpty {
                        // Shows and hides the panes (iPad: the inspector column).
                        Button(store.showingPanes ? "Hide Panes" : "Panes", systemImage: "rectangle.stack") {
                            store.showingPanes.toggle()
                        }
                    }
                    Button("Commands", systemImage: "command") { store.run("file.command-palette") }
                    if store.editing {
                        Button("Done", systemImage: "checkmark") { editor.endEditing() }
                            .buttonStyle(.glassProminent)
                    }
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
        } else if store.activeWindow?.loading == true {
            ProgressView()
        } else {
            ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note, or make one."))
        }
    }

    /// The note's name, which renames the file when edited (the title
    /// menu's Rename).
    func title(_ window: UInt64, _ name: String) -> Binding<String> {
        Binding {
            name
        } set: { new in
            let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != name else { return }
            store.flush()
            store.send(.window(window: window, input: .renameNote(name: trimmed)))
        }
    }
}

/// The focused block's path over the note: the note and the blocks above
/// the focused one, each a button that focuses it (the note: all of it).
struct FocusPathBar: View {
    let path: [FocusCrumb]
    let choose: (Int?) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(path.enumerated()), id: \.offset) { i, crumb in
                    if i > 0 {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    let last = i == path.count - 1
                    Button {
                        choose(crumb.line)
                    } label: {
                        Text(crumb.title.count > 32 ? String(crumb.title.prefix(30)) + "…" : crumb.title)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(last ? .primary : .secondary)
                    .disabled(last)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Focused block")
    }
}

/// A short message over the notes (a notice); a tap puts it away.
struct ToastView: View {
    let text: String
    var symbol: String?

    var body: some View {
        Label {
            Text(text)
        } icon: {
            if let symbol { Image(systemName: symbol) }
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 24)
    }
}

/// A note's banner (a conflict, a deleted file, a failed save, a read-only
/// file): its symbol and message, and its buttons.
struct BannerView: View {
    let banner: Banner
    let action: (BannerAction) -> Void

    var body: some View {
        let (symbol, tint, what): (String, Color, String) = switch banner.symbol {
        case .warning: ("exclamationmark.triangle.fill", .yellow, "Warning")
        case .trash: ("trash.fill", .secondary, "Deleted")
        case .lock: ("lock.fill", .secondary, "Read-only")
        }
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(banner.message).font(.subheadline)
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint).accessibilityLabel(what)
            }
            if !banner.buttons.isEmpty {
                HStack {
                    ForEach(banner.buttons, id: \.label) { b in
                        Button(b.label) { action(b.action) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Note banner")
    }
}

/// A note found by the list's search: its name, and its folder under it.
struct SearchRow: View {
    let name: String
    let folder: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text((name as NSString).lastPathComponent).foregroundStyle(.primary)
            if let folder { Text(folder).font(.footnote).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The open note in the Live Preview editor (KonijnEditor's UIKit editor).
struct NoteEditor: UIViewControllerRepresentable {
    let store: MobileStore

    func makeUIViewController(context: Context) -> MobileEditorController {
        store.note.editor
    }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {}

    static func dismantleUIViewController(_ editor: MobileEditorController, coordinator: ()) {
        editor.saveNow()
    }
}

/// A bare editor for `--script` runs.
struct ScenarioEditor: UIViewControllerRepresentable {
    let editor: MobileEditorController

    func makeUIViewController(context: Context) -> MobileEditorController { editor }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {}
}
#endif
