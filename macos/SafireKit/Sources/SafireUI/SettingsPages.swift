// The Settings pages, in SwiftUI forms (docs/spec-app.md §4.4, §5.4).

public import AppKit
import SwiftUI
import SafireCore
import SafireEditor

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

    static func all() -> [SettingsPage] {
        let store = SettingsStore()
        func host<V: View>(_ v: V) -> NSViewController {
            let c = NSHostingController(rootView: v.frame(minWidth: 620, idealWidth: 680, minHeight: 360))
            c.sizingOptions = [.preferredContentSize]
            return c
        }
        return [
            SettingsPage(title: "General", symbol: "gearshape", controller: host(GeneralPage(store: store))),
            SettingsPage(title: "Appearance", symbol: "paintbrush", controller: host(AppearancePage(store: store))),
            SettingsPage(title: "Editor", symbol: "character.cursor.ibeam", controller: host(EditorPage(store: store))),
            SettingsPage(title: "Tasks", symbol: "checklist", controller: host(TasksPage(store: store))),
        ] + extra.map { $0() } + [
            SettingsPage(title: "Keyboard", symbol: "keyboard", controller: host(KeyboardPage(model: KeyboardModel()))),
            SettingsPage(title: "Plugins", symbol: "puzzlepiece.extension", controller: host(PluginsPage())),
        ]
    }
}

/// The settings as SwiftUI sees them.
@MainActor @Observable
final class SettingsStore {
    var settings: SafireCore.Settings {
        didSet { AppServices.shared.settings = settings }
    }

    init() {
        settings = AppServices.shared.settings
    }

    func binding<T>(_ kp: WritableKeyPath<SafireCore.Settings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: kp] }, set: { self.settings[keyPath: kp] = $0 })
    }
}

struct GeneralPage: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section("Vault") {
                LabeledContent("Location") {
                    HStack {
                        Text(store.settings.vault ?? "No vault selected")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Change…") { chooseVault() }
                        Button("Show in Finder") {
                            if let v = store.settings.vault { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: v)]) }
                        }
                        .disabled(store.settings.vault == nil)
                    }
                }
                Text("The folder of notes Safire opens at launch.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Files") {
                Picker("New notes", selection: store.binding(\.newNoteLocation)) {
                    Text("In the current folder").tag("current")
                    Text("In the vault root").tag("root")
                }
                TextField("Attachments folder", text: Binding(
                    get: { store.settings.attachmentsFolder },
                    set: { store.settings.attachmentsFolder = $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }))
                Text("New notes go where ⌘N puts them; pasted and dropped files go to the attachments folder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
            Picker("Theme", selection: store.binding(\.theme)) {
                Text("Match System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            Picker("Text size", selection: store.binding(\.textScale)) {
                ForEach(textScaleSteps, id: \.self) { s in
                    Text("\(Int((s * 100).rounded()))%").tag(s)
                }
            }
            Text("Also View ▸ Zoom In / Zoom Out (⌘+ / ⌘−).").font(.caption).foregroundStyle(.secondary)
            Toggle("Readable line length", isOn: store.binding(\.readableLineLength))
            Text("Keep lines at a comfortable width instead of filling the window.").font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct EditorPage: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Picker("Open notes in", selection: store.binding(\.defaultView)) {
                Text("Editing view").tag("editing")
                Text("Reading view").tag("reading")
            }
            Text("⇧⌘E switches between editing and reading.").font(.caption).foregroundStyle(.secondary)
            Toggle("Auto-pair brackets", isOn: store.binding(\.autoPair))
            Text("Insert the closing ), ], } and ` automatically.").font(.caption).foregroundStyle(.secondary)
            Picker("Indent with", selection: store.binding(\.indent)) {
                Text("Tabs").tag("tab")
                Text("4 spaces").tag("4")
                Text("2 spaces").tag("2")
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
        Form {
            Section {
                HStack {
                    Text("Click a shortcut and type a new one. ⌫ removes it, Esc keeps it as it was.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Defaults") {
                        CommandRegistry.shared.resetAll()
                        model.version = CommandRegistry.shared.version
                    }
                }
            }
            ForEach(model.groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1, id: \.id) { c in
                        row(c)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .searchable(text: $model.query)
        .onDisappear { model.stop() }
    }

    @ViewBuilder func row(_ c: Command) -> some View {
        let keys = model.configured(c.id)
        let notes = model.notes(c.id)
        LabeledContent {
            HStack(spacing: 6) {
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
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                if !notes.isEmpty {
                    Text(notes).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
