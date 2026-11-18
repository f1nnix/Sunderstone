#if os(macOS)
// Settings ▸ Plugins (docs/spec-app.md §8.6–8.7).

import AppKit
import SwiftUI
import KonijnCore
import KonijnPlugins

@MainActor @Observable
final class PluginsModel {
    var version = 0

    init() {
        let previous = AppServices.shared.plugins?.onChange
        AppServices.shared.plugins?.onChange = { [weak self] in
            previous?()
            self?.version += 1
        }
    }

    var manager: PluginManager? { AppServices.shared.plugins }

    var entries: [PluginEntry] {
        _ = version
        return manager?.entries ?? []
    }

    var hasVault: Bool { AppServices.shared.main?.vault != nil }
}

struct PluginsPage: View {
    @State var model = PluginsModel()

    var body: some View {
        Form {
            if !model.hasVault {
                Section {
                    Text("Open a vault to use its plugins.")
                }
            } else {
                Section {
                    LabeledContent {
                        HStack {
                            Button("Show in Finder") {
                                if let url = model.manager?.makePluginsFolder() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            }
                            Button("Reload All") { model.manager?.rediscover() }
                        }
                    } label: {
                        Text("Plugins of this vault")
                        Text("Each plugin is a folder in .konijn/plugins with manifest.json and main.js. A plugin reloads by itself when its main.js changes.")
                    }
                }
                ForEach(model.entries, id: \.id) { entry in
                    Section {
                        Toggle(isOn: Binding(get: { entry.enabled }, set: { model.manager?.setEnabled(entry.id, $0) })) {
                            Text(entry.manifest.name)
                            Text(entry.about)
                        }
                        if entry.enabled {
                            LabeledContent {
                                HStack {
                                    Button("Reload") { model.manager?.reload(entry.id) }
                                    Button("Show Log") {
                                        if let url = model.manager?.logURL(for: entry.id), FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                    if !entry.builtin {
                                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.dir]) }
                                    }
                                }
                            } label: {
                                status(entry)
                            }
                            if entry.status == .running, let manager = model.manager {
                                ForEach(manager.settings(of: entry.id), id: \.key) { setting in
                                    SettingRow(manager: manager, plugin: entry.id, setting: setting, version: model.version)
                                }
                            }
                        } else if entry.statusText != nil {
                            LabeledContent { EmptyView() } label: { status(entry) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The plugin's state: "Running", "Starting…", or "Stopped" with why (in red).
    @ViewBuilder func status(_ entry: PluginEntry) -> some View {
        switch entry.status {
        case .running: Text("Running")
        case .starting: Text("Starting…")
        case .off: Text("Off")
        case .failed(let message):
            Text("Stopped")
            Text(message).foregroundStyle(.red)
        }
    }
}

/// One declared plugin setting.
struct SettingRow: View {
    let manager: PluginManager
    let plugin: String
    let setting: PluginSetting
    let version: Int

    var value: JSONValue { manager.settingValue(plugin, setting.key) }

    var string: String { if case .string(let s) = value { s } else { "" } }
    var number: Double { if case .number(let n) = value { n } else { 0 } }

    var body: some View {
        Group {
            switch setting.kind {
            case .toggle:
                Toggle(isOn: Binding(
                    get: { if case .bool(let b) = value { b } else { false } },
                    set: { manager.setSetting(plugin, setting.key, .bool($0)) })) { label }
            case let .number(min, max, step):
                let binding = Binding(
                    get: { number },
                    set: { manager.setSetting(plugin, setting.key, .number(Swift.min(Swift.max($0, min), max))) })
                LabeledContent {
                    HStack {
                        TextField(value: binding, format: .number) { Text(setting.title) }
                            .labelsHidden()
                            .frame(maxWidth: 120)
                        Stepper(value: binding, step: step) { Text(setting.title) }
                            .labelsHidden()
                    }
                } label: { label }
            case let .choice(options):
                Picker(selection: Binding(get: { string }, set: { manager.setSetting(plugin, setting.key, .string($0)) })) {
                    ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
                } label: { label }
            case .folder:
                // A folder that isn't there yet (the default, say) is still the choice shown.
                let choices = manager.folderChoices()
                Picker(selection: Binding(get: { string }, set: { manager.setSetting(plugin, setting.key, .string($0)) })) {
                    ForEach(choices, id: \.value) { Text($0.title).tag($0.value) }
                    if !choices.contains(where: { $0.value == string }) { Text(string).tag(string) }
                } label: { label }
            case .text:
                TextField(text: Binding(
                    get: { string },
                    set: { manager.setSetting(plugin, setting.key, .string($0.trimmingCharacters(in: .whitespaces))) }),
                          prompt: setting.placeholder.map { Text($0) }) { label }
            }
        }
        .id(version)
    }

    /// The setting's title, and its description under it.
    @ViewBuilder var label: some View {
        Text(setting.title)
        if let d = setting.description { Text(d) }
    }
}
#endif
