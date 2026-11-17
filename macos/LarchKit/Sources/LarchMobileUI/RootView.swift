#if os(iOS)
// The iOS app's window: the vault picker, or the vault's notes and the open
// note. (A first shell: the note shows in a plain text view until the Live
// Preview editor runs on UIKit.)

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
                NoteEditor(url: selection, index: model.index) { kind in
                    // A note link opens the note; other files come later.
                    if case let .note(target) = kind, let url = model.index?.resolveNote(target) { self.selection = url }
                }
                .navigationTitle(selection.deletingPathExtension().lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .ignoresSafeArea(.container, edges: .bottom)
            } else {
                ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note."))
            }
        }
    }
}

extension VaultNode {
    var childrenIfFolder: [VaultNode]? { isFolder ? children : nil }
}

/// The open note in the Live Preview editor (LarchEditor's UIKit editor).
struct NoteEditor: UIViewControllerRepresentable {
    let url: URL
    let index: VaultIndex?
    let open: (LinkTarget.Kind) -> Void

    func makeUIViewController(context: Context) -> MobileEditorController {
        let editor = MobileEditorController()
        editor.resolver = index
        editor.onOpenLink = open
        editor.open(url)
        return editor
    }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {
        if editor.url != url { editor.open(url) }
        editor.onOpenLink = open
    }

    static func dismantleUIViewController(_ editor: MobileEditorController, coordinator: ()) {
        editor.saveNow()
    }
}
#endif
