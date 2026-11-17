#if os(iOS)
// The iOS app's window: the vault picker, or the vault's notes and the open
// note in the Live Preview editor; the note's title renames it.

public import SwiftUI
import LarchCore
import LarchEditor

public struct RootView: View {
    @State private var model = MobileVault()
    @Environment(\.scenePhase) private var phase

    public init() {}

    /// `--script FILE` (and `--vault FOLDER`): run editor scenarios and quit.
    static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    public var body: some View {
        Group {
            if let script = Self.argument("--script") {
                ScenarioHost(path: script, vault: Self.argument("--vault"))
            } else if let vault = model.vault {
                NotesView(model: model, vault: vault)
            } else {
                VaultPicker(model: model)
            }
        }
        .task {
            // Screenshots and checks: `--open-sample` opens the sample vault.
            if CommandLine.arguments.contains("--open-sample") { await model.openSample() } else { await model.reopen() }
        }
        .onChange(of: phase) { if phase == .active { Task { await model.rescan() } } }
    }
}

struct VaultPicker: View {
    let model: MobileVault
    @State private var picking = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()
                Text("Larch").font(.largeTitle.weight(.semibold)).fontDesign(.serif)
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
    let model: MobileVault
    let vault: Vault
    /// `--open NOTE` (relative to the vault) opens a note at launch.
    @State private var selection: URL?
    /// The one editor, kept across notes (a rename saves it first).
    @State private var editor = MobileEditorController()
    @State private var editing = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                OutlineGroup(vault.tree, children: \.childrenIfFolder) { node in
                    if node.isFolder {
                        Label(node.name, systemImage: "folder")
                    } else {
                        Text(node.name).tag(node.url)
                    }
                }
            }
            .navigationTitle(vault.name)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Other Vault…", systemImage: "folder") { model.close() }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
            .refreshable { await model.rescan() }
            .task {
                if let i = CommandLine.arguments.firstIndex(of: "--open"), i + 1 < CommandLine.arguments.count {
                    selection = vault.root.appending(path: CommandLine.arguments[i + 1])
                }
            }
        } detail: {
            if let selection {
                NoteEditor(editor: editor, url: selection, index: model.index, generation: model.generation) { kind in
                    // A note link opens the note; other files come later.
                    if case let .note(target) = kind, let url = model.index?.resolveNote(target) { self.selection = url }
                }
                .navigationTitle(title(selection))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarRole(.editor)
                .toolbarTitleMenu {
                    RenameButton()
                    Button("Find in Note") { editor.showFind() }
                }
                .toolbar {
                    if editing {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark") { editor.endEditing() }
                        }
                    }
                }
                .onAppear { editor.onEditingChanged = { editing = $0 } }
                .ignoresSafeArea(.container, edges: .bottom)
            } else {
                ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note."))
            }
        }
        .alert("Couldn’t Rename", isPresented: Binding { model.error != nil } set: { if !$0 { model.clearError() } }) {
            Button("OK") {}
        } message: {
            Text(model.error ?? "")
        }
        .task {
            // Screenshots and checks: `--edit` puts the caret in the open note.
            guard CommandLine.arguments.contains("--edit") else { return }
            try? await Task.sleep(for: .milliseconds(900))
            editor.textView?.becomeFirstResponder()
        }
    }
}

extension NotesView {
    /// The note's name, which renames the file when edited (the title menu's
    /// Rename).
    func title(_ url: URL) -> Binding<String> {
        Binding {
            url.deletingPathExtension().lastPathComponent
        } set: { name in
            // (SwiftUI may commit the same name twice: the second finds it done.)
            guard let current = selection, name != current.deletingPathExtension().lastPathComponent else { return }
            editor.saveNow()
            guard let moved = model.rename(current, to: name) else { return }
            editor.followMove(to: moved)
            selection = moved
        }
    }
}

extension VaultNode {
    var childrenIfFolder: [VaultNode]? { isFolder ? children : nil }
}

/// The open note in the Live Preview editor (LarchEditor's UIKit editor).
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
        editor.open(url)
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
