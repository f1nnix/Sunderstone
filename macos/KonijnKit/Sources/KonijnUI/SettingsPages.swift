#if os(macOS)
// The Settings pages, in SwiftUI forms (docs/spec-app.md §4.4, §5.4).

public import AppKit
import SwiftUI
import KonijnCore
import KonijnEditor

@MainActor
struct SettingsPage {
    var title: String
    var symbol: String
    var controller: NSViewController
}

@MainActor
enum SettingsPages {
    /// Extra pages from other modules (Tasks, Plugins).
    static var extra: [() -> SettingsPage] = []

    /// Every pane has this width; the window keeps it when the pane changes.
    static let width: CGFloat = 600
    /// The most a pane is tall: a long list (Keyboard, Plugins) stops here and
    /// scrolls, so the window fits a 13-inch screen.
    static let maxHeight: CGFloat = 560

    static func all() -> [SettingsPage] {
        let store = SettingsStore()
        /// A pane as tall as its content, up to `maxHeight` (`fixed`: always
        /// that tall, for a list that would not fit anyway).
        func host<V: View>(_ v: V, fixed: Bool = false) -> NSViewController {
            let c = NSHostingController(rootView: v
                .frame(width: width, height: fixed ? maxHeight : nil)
                .frame(maxHeight: maxHeight))
            c.sizingOptions = [.preferredContentSize]
            return c
        }
        return [
            SettingsPage(title: "General", symbol: "gearshape", controller: host(GeneralPage(store: store))),
            SettingsPage(title: "Appearance", symbol: "paintbrush", controller: host(AppearancePage(store: store))),
            SettingsPage(title: "Editor", symbol: "character.cursor.ibeam", controller: host(EditorPage(store: store))),
            SettingsPage(title: "Tasks", symbol: "checklist", controller: host(TasksPage(store: store))),
        ] + extra.map { $0() } + [
            SettingsPage(title: "Keyboard", symbol: "keyboard", controller: host(KeyboardPage(model: KeyboardModel()), fixed: true)),
            SettingsPage(title: "Plugins", symbol: "puzzlepiece.extension", controller: host(PluginsPage())),
        ]
    }
}

/// The settings as SwiftUI sees them.
@MainActor @Observable
final class SettingsStore {
    var settings: KonijnCore.Settings {
        didSet { AppServices.shared.settings = settings }
    }

    init() {
        settings = AppServices.shared.settings
    }

    func binding<T>(_ kp: WritableKeyPath<KonijnCore.Settings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: kp] }, set: { self.settings[keyPath: kp] = $0 })
    }
}

struct GeneralPage: View {
    @Bindable var store: SettingsStore
    /// The attachments folder as typed, while it is being typed: the setting
    /// itself is trimmed, which must not take a space or "/" from under the caret.
    @State private var attachmentsDraft: String?
    @FocusState private var attachmentsFocused: Bool

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        Button("Change…") { chooseVault() }
                        Button("Show in Finder") {
                            if let v = store.settings.vault { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: v)]) }
                        }
                        .disabled(store.settings.vault == nil)
                    }
                } label: {
                    Text("Location")
                    Text(vaultPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(store.settings.vault ?? "")
                }
            } header: {
                Text("Vault")
            } footer: {
                Text("The folder of notes Konijn opens at launch.")
            }
            Section {
                Picker("New notes", selection: store.binding(\.newNoteLocation)) {
                    Text("In the current folder").tag("current")
                    Text("In the vault root").tag("root")
                }
                Picker("New attachments", selection: store.binding(\.attachmentLocation)) {
                    Text("Next to the note").tag("note")
                    Text("In a subfolder next to the note").tag("subfolder")
                    Text("In a folder of the vault").tag("folder")
                }
                if store.settings.attachmentLocation != "note" {
                    TextField(store.settings.attachmentLocation == "folder" ? "Folder" : "Subfolder", text: Binding(
                        get: { attachmentsDraft ?? store.settings.attachmentsFolder },
                        set: {
                            attachmentsDraft = $0
                            store.settings.attachmentsFolder = $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        }))
                        .focused($attachmentsFocused)
                        .onSubmit { attachmentsDraft = nil }
                        .onChange(of: attachmentsFocused) { if !attachmentsFocused { attachmentsDraft = nil } }
                }
            } header: {
                Text("Files")
            } footer: {
                Text("Pasted and dropped images and files are copied there; a name already in the vault gets a random suffix.")
            }
        }
        .formStyle(.grouped)
    }

    /// The vault folder, with ~ for the home folder.
    var vaultPath: String {
        guard let v = store.settings.vault else { return "No vault selected" }
        return NSString(string: v).abbreviatingWithTildeInPath
    }

    @MainActor func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use as Vault"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AppServices.shared.main?.openVault(url)
        store.settings = AppServices.shared.settings
    }
}

struct AppearancePage: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: store.binding(\.theme)) {
                    Text("Match System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                Picker(selection: store.binding(\.textScale)) {
                    ForEach(textScaleSteps, id: \.self) { s in
                        Text("\(Int((s * 100).rounded()))%").tag(s)
                    }
                } label: {
                    Text("Text size")
                }
                Toggle("Readable line length", isOn: store.binding(\.readableLineLength))
                Toggle("Serif headings", isOn: store.binding(\.serifHeadings))
            }
            if let path = AppServices.shared.main?.vault?.root.path(percentEncoded: false) {
                Section {
                    Picker(selection: Binding(
                        get: { VaultColor.of(path, in: store.settings) },
                        set: { store.settings.vaultColors[VaultColor.key(path)] = $0 == .none ? nil : $0.rawValue })) {
                        ForEach(VaultColor.allCases) { c in
                            Label { Text(c.title) } icon: { VaultColorSwatch(color: c.color) }.tag(c)
                        }
                    } label: {
                        Text("Colour")
                        Text("Tints the sidebar of this vault’s window.")
                    }
                } header: {
                    Text(AppServices.shared.main?.vault?.name ?? "Vault")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// A colour dot for the vault colour menu (an empty ring for none).
struct VaultColorSwatch: View {
    let color: NSColor?

    var body: some View {
        if let color {
            Image(nsImage: Self.dot(color))
        } else {
            Image(systemName: "circle.slash")
        }
    }

    static func dot(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}

struct EditorPage: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Picker(selection: store.binding(\.defaultView)) {
                    Text("Editing view").tag("editing")
                    Text("Reading view").tag("reading")
                } label: {
                    Text("Open notes in")
                }
                Toggle("Auto-pair brackets", isOn: store.binding(\.autoPair))
                Picker("Indent with", selection: store.binding(\.indent)) {
                    Text("Tabs").tag("tab")
                    Text("4 spaces").tag("4")
                    Text("2 spaces").tag("2")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Keyboard

@MainActor @Observable
final class KeyboardModel {
    var version = CommandRegistry.shared.version
    var query = ""
    /// The command and slot being recorded (slot nil: adding).
    var recording: (id: String, slot: Int?)?
    @ObservationIgnored var monitor: Any?

    let order = ["App", "File", "Edit", "Format", "View", "Go", "Window", "Help", "Planner", "Text"]

    var groups: [(String, [Command])] {
        _ = version
        let r = CommandRegistry.shared
        var cats = order
        for c in r.commands where !cats.contains(c.category) { cats.append(c.category) }
        return cats.compactMap { cat in
            let list = r.commands.filter { $0.category == cat && !$0.hidden && matches($0) }
            return list.isEmpty ? nil : (cat, list)
        }
    }

    func matches(_ c: Command) -> Bool {
        guard !query.isEmpty else { return true }
        let hay = [c.name, c.id, c.category, CommandRegistry.shared.hotkeys(c.id).map(Shortcut.display).joined(separator: " ")].joined(separator: " ")
        return hay.localizedCaseInsensitiveContains(query)
    }

    /// The keys shown for a command: the user's, else the defaults.
    func configured(_ id: String) -> [String] {
        let r = CommandRegistry.shared
        var seen = Set<String>()
        let keys = r.user[id] ?? (r.command(id)?.defaults.compactMap(Shortcut.normalize) ?? [])
        return keys.filter { seen.insert($0).inserted }
    }

    func isActive(_ id: String, _ keys: String) -> Bool {
        CommandRegistry.shared.bindings(of: id).first { $0.keys == keys }?.active ?? false
    }

    /// Conflict notes under a command.
    func notes(_ id: String) -> String {
        let r = CommandRegistry.shared
        return r.bindings(of: id).compactMap { b -> String? in
            guard let other = b.conflict, let o = r.command(other) else { return nil }
            let k = Shortcut.display(b.keys)
            if b.active { return "\(k) replaces \(o.title)" }
            if b.layer == .plugin && Keymap.protected.contains(b.keys) { return "\(k) stays with \(o.name)" }
            return "\(k) is used by \(o.title)"
        }.joined(separator: " · ")
    }

    func record(_ id: String, slot: Int?) {
        stop()
        recording = (id, slot)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.key(event) }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
    }

    func key(_ event: NSEvent) {
        guard let (id, slot) = recording else { return }
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if plain, event.keyCode == 53 { return stop() }  // Esc keeps it
        var keys = configured(id)
        if plain, event.keyCode == 51 || event.keyCode == 117 {  // ⌫ / ⌦ removes it
            if let slot, slot < keys.count { keys.remove(at: slot) }
            CommandRegistry.shared.setHotkeys(id, keys)
            version = CommandRegistry.shared.version
            return stop()
        }
        guard let k = KeyStroke.candidates(event).first, let stroke = KeyStroke(parsing: k), Keymap.acceptable(stroke, for: id) else { return }
        keys.removeAll { $0 == k }
        if let slot, slot < keys.count { keys[slot] = k } else { keys.append(k) }
        CommandRegistry.shared.setHotkeys(id, keys)
        version = CommandRegistry.shared.version
        stop()
    }
}

struct KeyboardPage: View {
    @Bindable var model: KeyboardModel

    var body: some View {
        let groups = model.groups
        Form {
            Section {
            } footer: {
                Text("Click a shortcut and type a new one. ⌫ removes it, Esc keeps it as it was.")
            }
            ForEach(groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1, id: \.id) { c in
                        row(c)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if groups.isEmpty { ContentUnavailableView.search(text: model.query) }
        }
        .safeAreaBar(edge: .top) {
            // The system's window margin: in line with the sections below.
            bar.scenePadding()
        }
        .onDisappear { model.stop() }
    }

    /// Search and Restore Defaults, which stay put while the list scrolls.
    var bar: some View {
        HStack {
            SearchField(text: $model.query, prompt: "Search")
            Button("Restore Defaults") {
                CommandRegistry.shared.resetAll()
                model.version = CommandRegistry.shared.version
            }
        }
    }

    @ViewBuilder func row(_ c: Command) -> some View {
        let keys = model.configured(c.id)
        let notes = model.notes(c.id)
        LabeledContent {
            HStack {
                ForEach(Array(keys.enumerated()), id: \.offset) { i, k in
                    let recordingThis = model.recording.map { $0.id == c.id && $0.slot == i } ?? false
                    Button(recordingThis ? "Type Shortcut…" : Shortcut.display(k)) { model.record(c.id, slot: i) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .strikethrough(!model.isActive(c.id, k) && !recordingThis)
                        .opacity(model.isActive(c.id, k) || recordingThis ? 1 : 0.5)
                        .help(model.isActive(c.id, k) ? "" : "Not active: another command has this shortcut")
                }
                let adding = model.recording.map { $0.id == c.id && $0.slot == nil } ?? false
                if keys.isEmpty || adding {
                    Button(adding ? "Type Shortcut…" : "Add Shortcut") { model.record(c.id, slot: nil) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if CommandRegistry.shared.isCustomized(c.id) {
                    Button("Default") {
                        CommandRegistry.shared.setHotkeys(c.id, nil)
                        model.version = CommandRegistry.shared.version
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
            }
        } label: {
            Text(c.name)
            if !notes.isEmpty { Text(notes) }
        }
    }
}

/// AppKit's search field. SwiftUI's `.searchable` puts its field in the
/// window's toolbar, and the Settings toolbar belongs to the panes.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor final class Coordinator: NSObject {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ sender: NSSearchField) { text.wrappedValue = sender.stringValue }
    }
}
#endif
