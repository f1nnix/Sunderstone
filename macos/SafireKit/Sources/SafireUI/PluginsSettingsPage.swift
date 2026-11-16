// Settings ▸ Plugins (docs/spec-app.md §8.6–8.7).

import AppKit
import SwiftUI
import SafireCore
import SafirePlugins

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
                Text("Open a vault to use its plugins.").foregroundStyle(.secondary)
            } else {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Plugins of this vault")
                            Text("Each plugin is a folder in .safire/plugins with manifest.json and main.js. A plugin reloads by itself when its main.js changes.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Show Folder") {
                            if let url = model.manager?.makePluginsFolder() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                        Button("Reload All") { model.manager?.rediscover() }
                    }
                }
                ForEach(model.entries, id: \.id) { entry in
                    Section(entry.manifest.name) {
                        Toggle(isOn: Binding(get: { entry.enabled }, set: { model.manager?.setEnabled(entry.id, $0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("On")
                                Text(entry.about).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let status = entry.statusText {
                            LabeledContent("Status") {
                                Text(status).foregroundStyle(entry.status == .starting ? Color.secondary : Color.red)
                            }
                        }
                        if entry.enabled {
                            LabeledContent("Plugin") {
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
                            }
                            if entry.status == .running, let manager = model.manager {
                                ForEach(manager.settings(of: entry.id), id: \.key) { setting in
                                    SettingRow(manager: manager, plugin: entry.id, setting: setting, version: model.version)
                                }
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// One declared plugin setting.
struct SettingRow: View {
    let manager: PluginManager
    let plugin: String
    let setting: PluginSetting
    let version: Int

    var value: JSONValue { manager.settingValue(plugin, setting.key) }

    var body: some View {
        Group {
            switch setting.kind {
            case .toggle:
                Toggle(setting.title, isOn: Binding(
                    get: { if case .bool(let b) = value { b } else { false } },
                    set: { manager.setSetting(plugin, setting.key, .bool($0)) }))
            case let .number(min, max, step):
                LabeledContent(setting.title) {
                    TextField("", value: Binding(
                        get: { if case .number(let n) = value { n } else { 0 } },
                        set: { manager.setSetting(plugin, setting.key, .number(Swift.min(Swift.max($0, min), max))) }),
                              format: .number)
                        .frame(maxWidth: 120)
                    Stepper("", value: Binding(
                        get: { if case .number(let n) = value { n } else { 0 } },
                        set: { manager.setSetting(plugin, setting.key, .number(Swift.min(Swift.max($0, min), max))) }), step: step)
                        .labelsHidden()
                }
            case let .choice(options):
                Picker(setting.title, selection: Binding(
                    get: { if case .string(let s) = value { s } else { "" } },
                    set: { manager.setSetting(plugin, setting.key, .string($0)) })) {
                    ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
                }
            case .folder:
                Picker(setting.title, selection: Binding(
                    get: { if case .string(let s) = value { s } else { "" } },
                    set: { manager.setSetting(plugin, setting.key, .string($0)) })) {
                    ForEach(manager.folderChoices(), id: \.value) { Text($0.title).tag($0.value) }
                }
            case .text:
                TextField(setting.title, text: Binding(
                    get: { if case .string(let s) = value { s } else { "" } },
                    set: { manager.setSetting(plugin, setting.key, .string($0.trimmingCharacters(in: .whitespaces))) }),
                          prompt: setting.placeholder.map { Text($0) })
            }
            if let d = setting.description {
                Text(d).font(.caption).foregroundStyle(.secondary)
            }
        }
        .id(version)
    }
}
