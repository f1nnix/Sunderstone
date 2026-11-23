#if os(iOS)
// Settings on iOS: the vault (where it is, Show in Files, another one), new
// notes, appearance, the editor and daily notes — the core's settings, in
// the Mac's words: every change goes to the core as a SettingsEdit and the
// form follows its snapshot. The settings are this device's (its own
// settings.json); what only the Mac has (its window, shortcuts, agents)
// isn't here.

import SwiftUI
import UIKit
import KonijnRust
import KonijnCore
import KonijnEditor

struct MobileSettingsView: View {
    @Bindable var store: MobileStore
    @Environment(\.dismiss) private var dismiss

    func binding<T>(_ kp: KeyPath<SettingsSnapshot, T>, _ edit: @escaping (T) -> SettingsEdit) -> Binding<T> {
        Binding(get: { store.settings[keyPath: kp] }, set: { store.edit(edit($0)) })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let vault = store.snapshot.vault {
                    Section {
                        LabeledContent("Name", value: vault.name)
                        LabeledContent("Location", value: VaultFolders.place(of: URL(filePath: vault.root, directoryHint: .isDirectory)))
                        Button("Show in Files", systemImage: "folder") { MobileStore.showInFiles(URL(filePath: vault.root, directoryHint: .isDirectory)) }
                        Button("Open Another Vault…", systemImage: "arrow.left.arrow.right") {
                            dismiss()
                            store.vaults.choose()
                        }
                    } header: {
                        Text("Vault")
                    }
                }
                Section {
                    Picker("New notes", selection: binding(\.newNoteLocation) { .newNoteLocation(location: $0) }) {
                        Text("In the current folder").tag("current")
                        Text("In the vault root").tag("root")
                    }
                } header: {
                    Text("Notes")
                }
                Section {
                    Picker("Theme", selection: binding(\.theme) { .theme(theme: $0) }) {
                        Text("Match System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    Picker(selection: binding(\.textScale) { .textScale(scale: $0) }) {
                        ForEach(textScaleSteps, id: \.self) { s in
                            Text("\(Int((s * 100).rounded()))%").tag(s)
                        }
                    } label: {
                        Text("Text size")
                    }
                    Toggle("Readable line length", isOn: binding(\.readableLineLength) { .readableLineLength(on: $0) })
                    Toggle("Serif headings", isOn: binding(\.serifHeadings) { .serifHeadings(on: $0) })
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("The text size is on top of the one in the system’s Settings ▸ Display & Brightness.")
                }
                Section {
                    Toggle("Auto-pair brackets", isOn: binding(\.autoPair) { .autoPair(on: $0) })
                    Picker("Indent with", selection: binding(\.indent) { .indent(indent: $0) }) {
                        Text("Tabs").tag("tab")
                        Text("4 spaces").tag("4")
                        Text("2 spaces").tag("2")
                    }
                } header: {
                    Text("Editor")
                }
                Section {
                    DraftRow("Folder", value: store.settings.dailyFolder, prompt: "The vault’s top") { store.edit(.dailyFolder(folder: $0)) }
                    DraftRow("Name format", value: store.settings.dailyFormat, prompt: "YYYY-MM-DD") { store.edit(.dailyFormat(format: $0)) }
                    DraftRow("Template", value: store.settings.dailyTemplate, prompt: "None") { store.edit(.dailyTemplate(template: $0)) }
                } header: {
                    Text("Daily Notes")
                } footer: {
                    Text("Today’s Note opens the note of the day in the folder, named with the format (moment.js tokens; a “/” makes folders), and a new one starts as a copy of the template note.")
                }
                Section {
                    LabeledContent("Version", value: Self.version)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// A text setting, sent when its field is done (Return, or the focus left).
struct DraftRow: View {
    let title: String
    let value: String
    let prompt: String
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    init(_ title: String, value: String, prompt: String, commit: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.prompt = prompt
        self.commit = commit
    }

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $draft, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .onSubmit { send() }
        }
        .onAppear { draft = value }
        .onChange(of: value) { if !focused { draft = value } }
        .onChange(of: focused) { if !focused { send() } }
    }

    func send() {
        let v = draft.trimmingCharacters(in: .whitespaces)
        if v != value { commit(v) }
    }
}
#endif
