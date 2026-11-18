#if os(macOS)
// Settings ▸ Plugins (docs/spec-app.md §8.6–8.7).

import AppKit
import SwiftUI
import KonijnCore
import KonijnPlugins
import KonijnSettingsUI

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
                                PluginStatusLabel(entry: entry)
                            }
                            if entry.status == .running, let manager = model.manager {
                                ForEach(manager.settings(of: entry.id), id: \.key) { setting in
                                    PluginSettingRow(manager: manager, plugin: entry.id, setting: setting, version: model.version)
                                }
                            }
                        } else if entry.statusText != nil {
                            LabeledContent { EmptyView() } label: { PluginStatusLabel(entry: entry) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
#endif
