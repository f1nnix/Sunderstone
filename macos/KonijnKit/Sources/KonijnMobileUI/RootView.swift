#if os(iOS)
// The iOS app's window: the vault picker (VaultPicker), or the vault's notes and the open
// note in the Live Preview editor. The list searches (Quick Open by touch),
// makes notes and folders, renames, shares and trashes them; the note's
// title renames it and finds in it; Commands opens the palette.

public import SwiftUI
import KonijnCore
import KonijnEditor

public struct RootView: View {
    let workspace: MobileWorkspace
    @Environment(\.scenePhase) private var phase

    public init(workspace: MobileWorkspace) {
        self.workspace = workspace
    }

    /// `--script FILE` (and `--vault FOLDER`): run editor scenarios and quit.
    static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    public var body: some View {
        let model = workspace.vault
        Group {
            if let script = Self.argument("--script") {
                ScenarioHost(path: script, vault: Self.argument("--vault"))
            } else if let vault = model.vault {
                NotesView(workspace: workspace, vault: vault)
            } else {
                VaultPicker(model: model)
            }
        }
        .onAppear { workspace.applyTheme() }
        .task {
            // Screenshots and checks: `--open-sample` opens the sample vault.
            if CommandLine.arguments.contains("--open-sample") { await model.openSample() } else { await model.reopen() }
        }
        .onChange(of: phase) {
            guard phase == .active else { return }
            Task { await model.rescan() }
            model.fetchMissing()
            workspace.becameActive()
        }
    }
}

struct NotesView: View {
    @Bindable var workspace: MobileWorkspace
    let vault: Vault
    @State private var query = ""
    @State private var newName = ""
    @State private var promptText = ""

    var editor: MobileEditorController { workspace.editor }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            if let selection = workspace.selection {
                NoteEditor(editor: editor, url: selection, index: workspace.vault.index, generation: workspace.vault.generation) { kind in
                    // A note link opens the note; other files come later.
                    if case let .note(target) = kind, let url = workspace.vault.index?.resolveNote(target) { workspace.open(url) }
                }
                .navigationTitle(title(selection))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarRole(.editor)
                .toolbarTitleMenu {
                    RenameButton()
                    Button("Find in Note") { editor.showFind() }
                    Button("Move to Trash", role: .destructive) { workspace.trash(selection) }
                }
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("Commands", systemImage: "command") { workspace.showPalette() }
                        if workspace.editing {
                            Button("Done", systemImage: "checkmark") { editor.endEditing() }
                                .buttonStyle(.glassProminent)
                        }
                    }
                    // On iPhone the note has the bar too (the list is
                    // off screen); on iPad it is under the list beside it.
                    if phone, !workspace.editing { bar(inNote: true) }
                }
                .ignoresSafeArea(.container, edges: .bottom)
            } else {
                ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note, or make one."))
            }
        }
        .sheet(item: $workspace.sheet, onDismiss: workspace.sheetDismissed) { kind in
            switch kind {
            case .customizeBar: BarEditor(workspace: workspace)
            case .settings: MobileSettingsView(workspace: workspace)
            default: SwitcherSheet(workspace: workspace, kind: kind).id(kind)
            }
        }
        .alert("Rename", isPresented: Binding { workspace.renaming != nil } set: { if !$0 { workspace.renaming = nil } }) {
            TextField("Name", text: $newName)
            Button("Rename") { if let url = workspace.renaming { workspace.rename(url, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        // A note opened from the search ends it (an open search would keep
        // sheets such as the palette from showing).
        .onChange(of: workspace.selection) { if workspace.selection != nil { workspace.searching = false } }
        .onChange(of: workspace.renaming) { newName = workspace.renaming?.deletingPathExtension().lastPathComponent ?? "" }
        .alert(workspace.vault.notice?.title ?? "", isPresented: Binding { workspace.vault.notice != nil } set: { if !$0 { workspace.vault.notice = nil } }) {
            Button("OK") {}
        } message: {
            Text(workspace.vault.notice?.message ?? "")
        }
        // A plugin asks for a line of text, or a yes or no (the buttons
        // answer; the alert going is theirs).
        .alert(workspace.prompting?.title ?? "", isPresented: Binding { workspace.prompting != nil } set: { _ in }) {
            TextField(workspace.prompting?.placeholder ?? "", text: $promptText)
            Button("OK") { workspace.answerPrompt(promptText) }
            Button("Cancel", role: .cancel) { workspace.answerPrompt(nil) }
        }
        .onChange(of: workspace.prompting?.id) { promptText = workspace.prompting?.value ?? "" }
        .alert(workspace.confirming?.confirmation.title ?? "", isPresented: Binding { workspace.confirming != nil } set: { _ in }) {
            let c = workspace.confirming?.confirmation
            Button(c?.confirm ?? "OK", role: c?.destructive == true ? .destructive : nil) { workspace.answerConfirm(true) }
            Button(c?.cancel ?? "Cancel", role: .cancel) { workspace.answerConfirm(false) }
        } message: {
            if let message = workspace.confirming?.confirmation.message { Text(message) }
        }
        // A plugin's notice.
        .overlay(alignment: .top) {
            if let toast = workspace.toast {
                // Under the navigation bar, clear of the title.
                ToastView(text: toast)
                    .padding(.top, 60)
                    .onTapGesture { workspace.toast = nil }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.smooth, value: workspace.toast)
        .task {
            if let i = CommandLine.arguments.firstIndex(of: "--open"), i + 1 < CommandLine.arguments.count {
                workspace.open(vault.root.appending(path: CommandLine.arguments[i + 1]))
            }
            // Screenshots and checks: `--edit` puts the caret in the open note.
            if CommandLine.arguments.contains("--edit") {
                try? await Task.sleep(for: .milliseconds(900))
                editor.textView?.becomeFirstResponder()
            }
            if let sheet = RootView.argument("--sheet").flatMap(MobileWorkspace.Sheet.init(rawValue:)) {
                try? await Task.sleep(for: .milliseconds(600))
                workspace.sheet = sheet
            }
        }
    }

    // MARK: The list

    var sidebar: some View {
        List(selection: $workspace.selection) {
            if workspace.vault.downloading > 0 {
                // A vault new to this device: iCloud is still sending notes.
                Label("Downloading ^[\(workspace.vault.downloading) note](inflect: true)…", systemImage: "icloud.and.arrow.down")
                    .foregroundStyle(.secondary)
            }
            if query.isEmpty {
                tree(vault.tree)
            } else {
                ForEach(workspace.searchNotes(query), id: \.url) { note in
                    NoteRow(note: note)
                        .tag(note.url)
                        .contextMenu { noteMenu(note.url) }
                        .swipeActions { trashButton(note.url) }
                }
            }
        }
        .overlay {
            if !query.isEmpty, workspace.searchNotes(query).isEmpty {
                ContentUnavailableView.search(text: query)
            } else if query.isEmpty, vault.tree.isEmpty, workspace.vault.downloading == 0 {
                ContentUnavailableView {
                    Label("No Notes", systemImage: "doc.text")
                } description: {
                    Text("This vault is empty.")
                } actions: {
                    Button("New Note") { workspace.newNote(in: vault.root) }
                }
            }
        }
        .searchable(text: $query, isPresented: $workspace.searching,
                    placement: phone ? .automatic : .navigationBarDrawer(displayMode: .always), prompt: "Notes")
        .searchToolbarBehavior(.minimize)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(vault.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Folder", systemImage: "folder.badge.plus") { workspace.newFolder(in: vault.root) }
                    Button("Commands", systemImage: "command") { workspace.showPalette() }
                    Button("Customize Toolbar…", systemImage: "slider.horizontal.3") { workspace.sheet = .customizeBar }
                    Button("Settings…", systemImage: "gearshape") { workspace.sheet = .settings }
                    Divider()
                    Button("Other Vault…", systemImage: "folder") { workspace.selection = nil; workspace.vault.close() }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
            bar(inNote: false)
        }
        .refreshable { await workspace.vault.rescan() }
    }

    var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// The vault's tree. A folder opens and closes where it is, with a tap
    /// on its row: it is never selected, so never opened as a note.
    func tree(_ nodes: [VaultNode]) -> AnyView {
        AnyView(ForEach(nodes) { node in
            if node.isFolder {
                DisclosureGroup(isExpanded: expanded(node.url)) {
                    tree(node.children)
                } label: {
                    Label(node.name, systemImage: "folder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture { withAnimation(.snappy) { toggle(node.url) } }
                        .selectionDisabled()
                        .contextMenu { folderMenu(node.url) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(workspace.expandedFolders.contains(node.url) ? "Closes the folder" : "Opens the folder")
                }
            } else {
                Text(node.name)
                    .tag(node.url)
                    .contextMenu { noteMenu(node.url) }
                    .swipeActions { trashButton(node.url) }
            }
        })
    }

    func expanded(_ url: URL) -> Binding<Bool> {
        Binding {
            workspace.expandedFolders.contains(url)
        } set: { open in
            if open { workspace.expandedFolders.insert(url) } else { workspace.expandedFolders.remove(url) }
        }
    }

    func toggle(_ url: URL) {
        if workspace.expandedFolders.contains(url) { workspace.expandedFolders.remove(url) } else { workspace.expandedFolders.insert(url) }
    }

    /// The actions under the notes, the user's own (Customize Toolbar…).
    /// On iPhone the search is one of them, a button that opens the field
    /// there (in a note: back to the list, searching); on iPad the field
    /// stays at the top of the list.
    @ToolbarContentBuilder func bar(inNote: Bool) -> some ToolbarContent {
        let actions = workspace.bar.shown(workspace.barActions(), id: \.id).map { a -> MobileWorkspace.PaletteCommand in
            guard inNote, a.id == "list.search" else { return a }
            var back = a
            back.run = { [workspace] in
                workspace.selection = nil
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    workspace.searching = true
                }
            }
            return back
        }
        let search = phone && !inNote ? actions.firstIndex { $0.id == "list.search" } : nil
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

    /// A tap runs it; a long press offers to take it off, or to choose
    /// what's there (a bar button's menu, as iOS's own have).
    func barButton(_ action: MobileWorkspace.PaletteCommand) -> some View {
        Menu {
            Button("Remove from Toolbar", systemImage: "minus.circle", role: .destructive) {
                withAnimation { workspace.bar.remove(action.id) }
            }
            Button("Customize Toolbar…", systemImage: "slider.horizontal.3") { workspace.show(.customizeBar) }
        } label: {
            Label(action.name, systemImage: action.icon ?? "bolt")
        } primaryAction: {
            if action.enabled { action.run() }
        }
        .foregroundStyle(action.enabled ? Color.primary : Color.secondary)
        .accessibilityHint(action.enabled ? "" : "Not available now")
    }

    @ViewBuilder func noteMenu(_ url: URL) -> some View {
        Button("Rename…", systemImage: "pencil") { workspace.renaming = url }
        ShareLink(item: url)
        Divider()
        trashButton(url)
    }

    @ViewBuilder func folderMenu(_ url: URL) -> some View {
        Button("New Note", systemImage: "square.and.pencil") { workspace.newNote(in: url) }
        Button("New Folder", systemImage: "folder.badge.plus") { workspace.newFolder(in: url) }
        Divider()
        Button("Rename…", systemImage: "pencil") { workspace.renaming = url }
        trashButton(url)
    }

    func trashButton(_ url: URL) -> some View {
        Button("Move to Trash", systemImage: "trash", role: .destructive) { workspace.trash(url) }
    }

    /// The note's name, which renames the file when edited (the title menu's
    /// Rename).
    func title(_ url: URL) -> Binding<String> {
        Binding {
            url.deletingPathExtension().lastPathComponent
        } set: { name in
            // (SwiftUI may commit the same name twice: the second finds it done.)
            guard let current = workspace.selection else { return }
            workspace.rename(current, to: name)
        }
    }
}

/// A short message over the notes (a plugin's notice); a tap puts it away.
struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 24)
    }
}

extension VaultNode {
}

/// The open note in the Live Preview editor (KonijnEditor's UIKit editor).
struct NoteEditor: UIViewControllerRepresentable {
    let editor: MobileEditorController
    let url: URL
    let index: VaultIndex?
    /// The index's generation: a new index restyles the note's links.
    let generation: Int
    let open: (LinkTarget.Kind) -> Void

    final class Coordinator {
        var generation = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> MobileEditorController {
        update(editor, context.coordinator)
        // The workspace opened it already (where a plugin may have put the
        // caret); a note shown again may have changed on disk meanwhile.
        if editor.url != url { editor.open(url) } else { editor.syncWithDisk() }
        return editor
    }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {
        update(editor, context.coordinator)
        if editor.url != url { editor.open(url) }
    }

    func update(_ editor: MobileEditorController, _ coordinator: Coordinator) {
        if coordinator.generation != generation {
            coordinator.generation = generation
            editor.resolver = index
            editor.completions = { [index] q in index?.complete(q, limit: 8) ?? [] }
        }
        editor.onOpenLink = open
    }

    static func dismantleUIViewController(_ editor: MobileEditorController, coordinator: ()) {
        editor.saveNow()
    }
}
#endif
