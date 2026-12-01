#if os(iOS)
// The iOS app's window: the vault picker (VaultPicker), or the vault's notes
// (the core's sidebar tree, a screen per folder: FolderList) and the open
// note in the Live Preview editor, with the panes beside it (iPad) or in a
// sheet (iPhone). The list searches, makes notes and folders, renames,
// shares and trashes them; the note's title renames it and finds in it;
// Commands opens the palette.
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
    /// `--panes` shows the panes, `--sheet palette|quickOpen|settings|toolbar` a sheet.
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
        case "toolbar": store.sheet = .customizeBar
        default: break
        }
    }
}

struct NotesView: View {
    @Bindable var store: MobileStore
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
            case .customizeBar: BarEditor(store: store)
            }
        }
        .alert(renameTitle, isPresented: Binding { store.renaming != nil } set: { if !$0 { cancelRename() } }) {
            TextField("Name", text: $newName)
                .autocorrectionDisabled()
            Button("Rename") { commitRename() }
            Button("Cancel", role: .cancel) { cancelRename() }
        }
        .onChange(of: store.renaming) { newName = store.renaming?.name ?? "" }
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

    /// The vault's folders, a screen each: the top, then the folders gone
    /// into (Back goes up one).
    var sidebar: some View {
        NavigationStack(path: $store.folderPath) {
            FolderList(store: store, folder: "")
                .navigationDestination(for: FolderRoute.self) { route in
                    FolderList(store: store, folder: route.path)
                }
        }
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
                Button("Add to Panes", systemImage: "rectangle.stack.badge.plus") {
                    store.flush()
                    store.run("file.add-to-panes")
                }
                Button("Move to Trash", systemImage: "trash", role: .destructive) { store.run("file.move-to-trash") }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if !store.windowTabs.isEmpty {
                        // Shows and hides the inspector: the panes and Contents
                        // (iPad: the inspector column).
                        Button(store.showingPanes ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing") {
                            store.showingPanes.toggle()
                        }
                    }
                    Button("Commands", systemImage: "command") { store.run("file.command-palette") }
                    if store.editing {
                        Button("Done", systemImage: "checkmark") { editor.endEditing() }
                            .buttonStyle(.glassProminent)
                    }
                }
                // On iPhone the note has the bar too, while the keyboard is
                // down (the list is off screen); on iPad it is under the
                // list beside the note.
                if phone, !store.editing { noteBar }
            }
            .ignoresSafeArea(.container, edges: .bottom)
        } else if store.activeWindow?.loading == true {
            ProgressView()
        } else {
            ContentUnavailableView("No Note", systemImage: "doc.text", description: Text("Choose a note, or make one."))
        }
    }

    /// The bar under a note (iPhone): its Search goes back to the list,
    /// searching.
    @ToolbarContentBuilder var noteBar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            ForEach(store.bar.shown(store.barActions(), id: \.id)) { action in
                BarButton(store: store, action: action) {
                    if action.id == "list.search" { store.askSearch() } else { store.runBarAction(action) }
                }
            }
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
