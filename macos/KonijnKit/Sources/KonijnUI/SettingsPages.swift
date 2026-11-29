#if os(macOS)
// The Settings pages, SwiftUI forms over the core's settings
// (docs/spec-app.md §4.4, §5.4): every change goes to the core as a
// SettingsEdit or KeysEdit, and the pages follow its snapshot.

public import AppKit
import SwiftUI
import KonijnRust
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
    /// Every pane has this width; the window keeps it when the pane changes.
    static let width: CGFloat = 600
    /// The most a pane is tall: a long list (Keyboard) stops here and
    /// scrolls, so the window fits a 13-inch screen.
    static let maxHeight: CGFloat = 560

    static func all(_ store: AppStore) -> [SettingsPage] {
        let model = SettingsModel(store: store)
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
            SettingsPage(title: "General", symbol: "gearshape", controller: host(GeneralPage(model: model))),
            SettingsPage(title: "Appearance", symbol: "paintbrush", controller: host(AppearancePage(model: model))),
            SettingsPage(title: "Editor", symbol: "character.cursor.ibeam", controller: host(EditorPage(model: model))),
            SettingsPage(title: "Daily Notes", symbol: "calendar", controller: host(DailyNotesPage(model: model))),
            SettingsPage(title: "Agents", symbol: "sparkles", controller: host(AgentsPage(model: model))),
            SettingsPage(title: "Keyboard", symbol: "keyboard", controller: host(KeyboardPage(model: KeyboardModel(store: store)), fixed: true)),
        ]
    }
}

/// The core's settings as SwiftUI sees them.
@MainActor @Observable
final class SettingsModel {
    @ObservationIgnored unowned let store: AppStore
    private(set) var settings: SettingsSnapshot

    init(store: AppStore) {
        self.store = store
        settings = store.settings
        store.onSettingsChanged.append { [weak self] in
            guard let self else { return }
            self.settings = self.store.settings
        }
    }

    /// A setting's binding: reads the core's value, writes an edit.
    func binding<T>(_ kp: KeyPath<SettingsSnapshot, T>, _ edit: @escaping (T) -> SettingsEdit) -> Binding<T> {
        Binding(get: { self.settings[keyPath: kp] }, set: { self.store.edit(edit($0)) })
    }
}

struct GeneralPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        Button("Change…") { chooseVault() }
                        Button("Show in Finder") {
                            if let v = model.settings.vault { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: v)]) }
                        }
                        .disabled(model.settings.vault == nil)
                    }
                } label: {
                    Text("Location")
                    Text(vaultPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.settings.vault ?? "")
                }
            } header: {
                Text("Vault")
            } footer: {
                Text("The folder of notes Konijn opens at launch.")
            }
            Section {
                Picker("New notes", selection: model.binding(\.newNoteLocation) { .newNoteLocation(location: $0) }) {
                    Text("In the current folder").tag("current")
                    Text("In the vault root").tag("root")
                }
                Picker("New attachments", selection: model.binding(\.attachmentLocation) { .attachmentLocation(location: $0) }) {
                    Text("Next to the note").tag("note")
                    Text("In a subfolder next to the note").tag("subfolder")
                    Text("In a folder of the vault").tag("folder")
                }
                if model.settings.attachmentLocation != "note" {
                    DraftField(model.settings.attachmentLocation == "folder" ? "Folder" : "Subfolder", value: model.settings.attachmentsFolder) {
                        model.store.edit(.attachmentsFolder(folder: $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))))
                    }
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
        guard let v = model.settings.vault else { return "No vault selected" }
        return NSString(string: v).abbreviatingWithTildeInPath
    }

    @MainActor func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use as Vault"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.store.flushEditors()
        model.store.send(.openVault(path: url.path(percentEncoded: false), note: nil))
    }
}

struct AppearancePage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: model.binding(\.theme) { .theme(theme: $0) }) {
                    Text("Match System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                Picker(selection: model.binding(\.textScale) { .textScale(scale: $0) }) {
                    ForEach(textScaleSteps, id: \.self) { s in
                        Text("\(Int((s * 100).rounded()))%").tag(s)
                    }
                } label: {
                    Text("Text size")
                }
                Toggle("Readable line length", isOn: model.binding(\.readableLineLength) { .readableLineLength(on: $0) })
                Toggle("Serif headings", isOn: model.binding(\.serifHeadings) { .serifHeadings(on: $0) })
            }
        }
        .formStyle(.grouped)
    }
}

struct EditorPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Picker("Open notes in", selection: model.binding(\.defaultView) { .defaultView(view: $0) }) {
                    Text("Editing view").tag("editing")
                    Text("Reading view").tag("reading")
                }
                Toggle("Auto-pair brackets", isOn: model.binding(\.autoPair) { .autoPair(on: $0) })
                Picker("Indent with", selection: model.binding(\.indent) { .indent(indent: $0) }) {
                    Text("Tabs").tag("tab")
                    Text("4 spaces").tag("4")
                    Text("2 spaces").tag("2")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct DailyNotesPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                DraftField("Folder", value: model.settings.dailyFolder, prompt: "The vault’s top") {
                    model.store.edit(.dailyFolder(folder: $0))
                }
                DraftField("Name format", value: model.settings.dailyFormat, prompt: "YYYY-MM-DD") {
                    model.store.edit(.dailyFormat(format: $0))
                }
                DraftField("Template", value: model.settings.dailyTemplate, prompt: "None") {
                    model.store.edit(.dailyTemplate(template: $0))
                }
            } footer: {
                Text("Today’s Note opens the note of the day in the folder, named with the format (moment.js tokens; a “/” makes folders), and a new one starts as a copy of the template note.")
            }
        }
        .formStyle(.grouped)
    }
}

/// The program agents run as (`agent_command`), and the setup of Konijn's
/// tools for Claude Code outside the app (docs/agents-guide.md).
struct AgentsPage: View {
    @Bindable var model: SettingsModel
    /// The helper beside this copy of Konijn (`Contents/Helpers/konijn`).
    let helper = bundledHelper()

    var body: some View {
        Form {
            Section {
                DraftField("Command", value: AgentCommandLine.join(model.settings.agentCommand)) {
                    model.store.edit(.agentCommand(command: AgentCommandLine.split($0)))
                }
                .help(AgentCommandLine.join(model.settings.agentCommand))
                HStack {
                    Spacer()
                    Button("Reset to Default") { model.store.edit(.agentCommand(command: nil)) }
                        .disabled(!model.settings.agentCommandCustom)
                }
                Picker("Permissions", selection: Binding(
                    get: { model.settings.agentPermissionMode },
                    set: { model.store.edit(.agentPermissionMode(mode: $0)) }
                )) {
                    ForEach(agentPermissionModes(), id: \.self) { mode in
                        Text(PermissionMode.describe(mode).title).tag(mode)
                    }
                }
                .help(PermissionMode.describe(model.settings.agentPermissionMode).help)
            } header: {
                Text("Runs in the Background")
            } footer: {
                Text("What Shortcuts and konijn agent ask start, in the note’s folder: the program and its arguments; {prompt}, {system}, {cwd}, {permission_mode}, {vault}, {note}, {skill} and {mcp_config} are filled in for each run. Empty: Claude Code. A notification says how a run went; click it to open the run in the Claude app. Ask Agent… and the skills open the Claude app instead.")
            }
            Section {
                LabeledContent("Helper") {
                    Text(helper.map { NSString(string: $0).abbreviatingWithTildeInPath } ?? "Not in this copy of Konijn")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(helper ?? "")
                }
                HStack {
                    Button("Agents in Konijn Help") { model.store.run("help.konijn-help") }
                        .buttonStyle(.link)
                    Spacer()
                    Button("Copy Setup for Claude Code") {
                        guard let helper else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AgentCommandLine.claudeSetup(helper: helper), forType: .string)
                    }
                    .disabled(helper == nil)
                }
            } header: {
                Text("Claude Code in the Claude App and the Terminal")
            } footer: {
                Text("Ask Agent… opens a new session in the Claude app, in the note’s folder. To give its sessions Konijn’s tools (what you’re looking at, panes, notifications), paste the setup in a terminal once; Claude Code in a terminal gets them too. Runs in the background get them by themselves.")
            }
            RemoteAccessSection(model: model)
        }
        .formStyle(.grouped)
    }
}

/// Remote access (`remote_mcp`): Konijn's tools over HTTP for agents on
/// other machines, with a token; its address and port show while it is on.
struct RemoteAccessSection: View {
    @Bindable var model: SettingsModel

    var remote: RemoteMcpSnapshot { model.settings.remoteMcp }

    var body: some View {
        Section {
            Toggle(isOn: model.binding(\.remoteMcp.enabled) { .remoteMcpEnabled(on: $0) }) {
                Text("Remote access")
                if let error = remote.error, remote.enabled {
                    Text(error).foregroundStyle(.red)
                } else if remote.listening != nil {
                    Text("Listening at \(remote.url)")
                } else {
                    Text("Konijn’s tools over HTTP, for agents on other machines")
                }
            }
            if remote.enabled {
                DraftField("Address", value: remote.address, prompt: "127.0.0.1") {
                    model.store.edit(.remoteMcpAddress(address: $0))
                }
                DraftField("Port", value: String(remote.port), prompt: "7337") {
                    if let port = UInt16($0.trimmingCharacters(in: .whitespaces)) { model.store.edit(.remoteMcpPort(port: port)) }
                }
                LabeledContent("Token") {
                    HStack {
                        Text(remote.token.map(Self.masked) ?? "None yet")
                            .monospaced()
                            .foregroundStyle(.secondary)
                        Button("Copy") { if let token = remote.token { Self.copy(token) } }
                            .disabled(remote.token == nil)
                        Button("Regenerate") { model.store.edit(.remoteMcpNewToken) }
                            .disabled(remote.token == nil)
                    }
                }
                HStack {
                    Spacer()
                    Button("Copy Client Setup") { if let setup = remote.clientSetup { Self.copy(setup) } }
                        .disabled(remote.clientSetup == nil)
                }
            }
        } header: {
            Text("Remote Access")
        } footer: {
            Text("No TLS: from another machine, use it through Tailscale or an SSH tunnel.")
        }
    }

    /// The token's last characters only.
    static func masked(_ token: String) -> String {
        String(repeating: "•", count: 12) + token.suffix(4)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// An agent command as one line of text: arguments separated by spaces,
/// one with spaces (or quotes, or nothing) in double quotes, `\` escaping
/// `"` and `\` there; single quotes keep what they hold as it is.
enum AgentCommandLine {
    static func join(_ args: [String]) -> String {
        args.map { a in
            guard a.isEmpty || a.contains(where: { $0.isWhitespace || "\"'\\".contains($0) }) else { return a }
            return "\"" + a.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }.joined(separator: " ")
    }

    static func split(_ line: String) -> [String] {
        var args: [String] = []
        var current = "", started = false
        var quote: Character?
        var escaped = false
        for c in line {
            if escaped {
                current.append(c)
                escaped = false
            } else if c == "\\" && quote != "'" {
                escaped = true
                started = true
            } else if let q = quote {
                if c == q { quote = nil } else { current.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
                started = true
            } else if c.isWhitespace {
                if started { args.append(current) }
                current = ""
                started = false
            } else {
                current.append(c)
                started = true
            }
        }
        if started { args.append(current) }
        return args
    }

    /// The agents guide's line that adds Konijn's MCP server to Claude
    /// Code for every folder.
    static func claudeSetup(helper: String) -> String {
        let quoted = helper.reduce(into: "") { out, c in
            if "\"\\$`".contains(c) { out.append("\\") }
            out.append(c)
        }
        return "claude mcp add --scope user --transport stdio konijn -- \"\(quoted)\" mcp"
    }
}

/// Claude Code's permission modes (`--permission-mode`), as Settings names
/// them.
enum PermissionMode {
    static func describe(_ mode: String) -> (title: String, help: String) {
        switch mode {
        case "acceptEdits": ("Accept Edits", "Edits files without asking; asks before running commands and the rest")
        case "manual": ("Ask Permissions", "Asks before editing a file, running a command or anything else that changes things")
        case "auto": ("Auto", "Claude Code decides what is safe to do without asking, and asks about the rest")
        case "plan": ("Plan Mode", "Looks around and proposes a plan; changes nothing")
        case "bypassPermissions": ("Bypass Permissions", "Does everything without asking")
        default: (mode, mode)
        }
    }
}

/// A text setting edited as a draft and committed on Return or when the
/// field loses focus (so a half-typed value never takes effect). What was
/// committed shows until the core's value comes back; a field being edited
/// keeps its own text (AppKit's field editor), so when the value changes
/// (the commit came back, Reset to Default) the field lets go of the
/// keyboard and shows it.
struct DraftField: View {
    let title: String
    let value: String
    let prompt: String?
    let commit: (String) -> Void
    @State private var draft: String?
    /// Committed, until the core's value comes back.
    @State private var sent: String?
    @FocusState private var focused: Bool

    init(_ title: String, value: String, prompt: String? = nil, commit: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.prompt = prompt
        self.commit = commit
    }

    var body: some View {
        TextField(title, text: Binding(get: { draft ?? sent ?? value }, set: { draft = $0 }), prompt: prompt.map { Text($0) })
            .focused($focused)
            .onSubmit(done)
            .onChange(of: focused) { if !focused { done() } }
            .onChange(of: value) {
                draft = nil
                sent = nil
                focused = false
            }
            .task(id: sent) {
                // A commit the core took as it was (or turned down): its value again.
                guard sent != nil else { return }
                try? await Task.sleep(for: .seconds(1))
                sent = nil
            }
    }

    private func done() {
        if let draft, draft != value {
            commit(draft)
            sent = draft
        }
        draft = nil
    }
}

// MARK: - Keyboard

/// The commands and their shortcuts, from the core (`commands`,
/// `key_table`); edits go back as KeysEdit.
@MainActor @Observable
final class KeyboardModel {
    @ObservationIgnored unowned let store: AppStore
    private(set) var commands: [CommandItem] = []
    private(set) var bindings: [String: [KeyBindingItem]] = [:]
    var query = ""
    /// The command and slot being recorded (slot nil: adding).
    var recording: (id: String, slot: Int?)?
    @ObservationIgnored var monitor: Any?

    let order = ["App", "File", "Edit", "Format", "View", "Go", "Window", "Help", "Daily Notes", "Table", "Text"]

    init(store: AppStore) {
        self.store = store
        load()
        store.onCommandsChanged.append { [weak self] in self?.load() }
    }

    private func load() {
        // The folders' skills have no shortcuts of their own.
        commands = store.commands.filter { !$0.id.hasPrefix("agent.skill:") }
        bindings = Dictionary(grouping: store.keyTable, by: \.command)
    }

    var groups: [(String, [CommandItem])] {
        var cats = order
        for c in commands where !cats.contains(c.category) { cats.append(c.category) }
        return cats.compactMap { cat in
            let list = commands.filter { $0.category == cat && matches($0) }
            return list.isEmpty ? nil : (cat, list)
        }
    }

    func matches(_ c: CommandItem) -> Bool {
        guard !query.isEmpty else { return true }
        let keys = (bindings[c.id] ?? []).map(\.display).joined(separator: " ")
        return [c.name, c.id, c.category, keys].joined(separator: " ").localizedCaseInsensitiveContains(query)
    }

    /// A command's shortcuts, in order (active or not).
    func keys(_ id: String) -> [KeyBindingItem] { bindings[id] ?? [] }

    /// Conflict notes under a command.
    func notes(_ id: String) -> String {
        keys(id).compactMap { b -> String? in
            guard let other = b.conflict, let o = store.commandsByID[other] else { return nil }
            return b.active ? "\(b.display) replaces \(o.category): \(o.name)" : "\(b.display) is used by \(o.category): \(o.name)"
        }.joined(separator: " · ")
    }

    func set(_ id: String, _ keys: [String]?) {
        store.send(.keys(edit: .set(command: id, keys: keys)))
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
        var list = keys(id).map(\.keys)
        if plain, event.keyCode == 51 || event.keyCode == 117 {  // ⌫ / ⌦ removes it
            if let slot, slot < list.count { list.remove(at: slot) }
            set(id, list)
            return stop()
        }
        guard let k = KeyStrokeSpelling.first(event), shortcutAcceptable(keys: k, command: id) else { return }
        list.removeAll { $0 == k }
        if let slot, slot < list.count { list[slot] = k } else { list.append(k) }
        set(id, list)
        stop()
    }
}

/// The core's spelling of a key press (KonijnCore.KeyStroke).
@MainActor
enum KeyStrokeSpelling {
    static func first(_ event: NSEvent) -> String? {
        KeyStroke.candidates(event).first.flatMap { normalizeKeys(keys: $0) }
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
            bar.scenePadding()
        }
        .onDisappear { model.stop() }
    }

    /// Search and Restore Defaults, which stay put while the list scrolls.
    var bar: some View {
        HStack {
            SearchField(text: $model.query, prompt: "Search")
            Button("Restore Defaults") {
                model.store.send(.keys(edit: .resetAll))
            }
        }
    }

    @ViewBuilder func row(_ c: CommandItem) -> some View {
        let keys = model.keys(c.id)
        let notes = model.notes(c.id)
        LabeledContent {
            HStack {
                ForEach(Array(keys.enumerated()), id: \.offset) { i, k in
                    let recordingThis = model.recording.map { $0.id == c.id && $0.slot == i } ?? false
                    Button(recordingThis ? "Type Shortcut…" : k.display) { model.record(c.id, slot: i) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .strikethrough(!k.active && !recordingThis)
                        .opacity(k.active || recordingThis ? 1 : 0.5)
                        .help(k.active ? "" : "Not active: another command has this shortcut")
                }
                let adding = model.recording.map { $0.id == c.id && $0.slot == nil } ?? false
                if keys.isEmpty || adding {
                    Button(adding ? "Type Shortcut…" : "Add Shortcut") { model.record(c.id, slot: nil) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if c.customized {
                    Button("Default") { model.set(c.id, nil) }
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
