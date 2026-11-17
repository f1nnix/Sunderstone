#if os(iOS)
// The iOS app's window: the vault picker, or the vault's notes and the open
// note. (A first shell: the note shows in a plain text view until the Live
// Preview editor runs on UIKit.)

public import SwiftUI
import LarchCore

public struct RootView: View {
    @State private var model = MobileVault()
    @Environment(\.scenePhase) private var phase

    public init() {}

    public var body: some View {
        Group {
            if let vault = model.vault {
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
                PlainNoteView(url: selection).id(selection)
            } else {
                ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note."))
            }
        }
    }
}

extension VaultNode {
    var childrenIfFolder: [VaultNode]? { isFolder ? children : nil }
}

/// The note's text, editable and saved as it changes (temporary, until the
/// Live Preview editor runs on UIKit).
struct PlainNoteView: View {
    let url: URL
    @State private var text = ""
    @State private var file: NoteFile?
    @State private var save: Task<Void, Never>?

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .padding(.horizontal)
            .navigationTitle(url.deletingPathExtension().lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .task {
                if let f = try? Disk.readNote(url) {
                    file = f
                    text = f.text
                }
            }
            .onChange(of: text) {
                guard let f = file, !f.lossy, text != f.text else { return }
                save?.cancel()
                save = Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    if (try? Disk.writeNote(url, text: text, format: f.format)) != nil {
                        file?.text = text
                    }
                }
            }
    }
}
#endif
