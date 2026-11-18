#if os(iOS)
// The iOS app's window: the vault picker, or the vault's notes and the open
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
            workspace.becameActive()
        }
    }
}

struct VaultPicker: View {
    let model: MobileVault
    @State private var picking = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()
                Text("Konijn").font(.largeTitle.weight(.semibold)).fontDesign(.serif)
                Text("Markdown notes in a folder of your own.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    picking = true
                } label: {
                    Label("Open a Folder…", systemImage: "folder").frame(maxWidth: 320)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                Button {
                    Task { await model.openSample() }
                } label: {
                    Text("Try the Sample Vault").frame(maxWidth: 320)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                if let error = model.error {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                Spacer().frame(height: 24)
            }
            .padding()
            .disabled(model.opening)
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                if case let .success(url) = result { Task { await model.open(folder: url) } }
            }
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
            if query.isEmpty {
                OutlineGroup(vault.tree, children: \.childrenIfFolder) { node in
                    if node.isFolder {
                        Label(node.name, systemImage: "folder")
                            .contextMenu { folderMenu(node.url) }
                    } else {
                        Text(node.name)
                            .tag(node.url)
                            .contextMenu { noteMenu(node.url) }
                            .swipeActions { trashButton(node.url) }
                    }
                }
            } else {
                ForEach(workspace.searchNotes(query), id: \.url) { note in
                    NoteRow(note: note)
                        .tag(note.url)
                        .contextMenu { noteMenu(note.url) }
                        .swipeActions { trashButton(note.url) }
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
            bar
        }
        .refreshable { await workspace.vault.rescan() }
    }

    var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// The actions under the notes, the user's own (Customize Toolbar…).
    /// On iPhone the search is one of them, a button that opens the field
    /// there; on iPad the field stays at the top of the list.
    @ToolbarContentBuilder var bar: some ToolbarContent {
        let actions = workspace.bar.shown(workspace.barActions(), id: \.id)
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

    func barButton(_ action: MobileWorkspace.PaletteCommand) -> some View {
        Button(action.name, systemImage: action.icon ?? "bolt", action: action.run)
            .disabled(!action.enabled)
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
    var childrenIfFolder: [VaultNode]? { isFolder ? children : nil }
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
