#if os(iOS)
// Settings on iOS: the vault (where it is, Show in Files, another one), new
// notes, appearance, the editor, and the vault's plugins with their
// settings. The rows are the Mac's own (KonijnSettingsUI); what only the Mac
// has (the window, Reminders sync, shortcuts) isn't here. The settings are
// this device's; plugins and their settings are the vault's, so they are the
// same on every device.

import SwiftUI
import UIKit
import KonijnCore
import KonijnPlugins
import KonijnSettingsUI

struct MobileSettingsView: View {
    @Bindable var workspace: MobileWorkspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let vault = workspace.vault.vault {
                    Section {
                        LabeledContent("Name", value: vault.name)
                        LabeledContent("Location", value: Self.place(of: vault.root))
                        Button("Show in Files", systemImage: "folder") { Self.showInFiles(vault.root) }
                        Button("Open Another Vault…", systemImage: "arrow.left.arrow.right") {
                            dismiss()
                            workspace.selection = nil
                            workspace.vault.close()
                        }
                    } header: {
                        Text("Vault")
                    }
                }
                Section {
                    NewNotesPicker(settings: $workspace.settings)
                } header: {
                    Text("Notes")
                }
                Section {
                    AppearanceOptions(settings: $workspace.settings)
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("The text size is on top of the one in the system’s Settings ▸ Display & Brightness.")
                }
                Section {
                    EditingOptions(settings: $workspace.settings)
                } header: {
                    Text("Editor")
                }
                if workspace.vault.vault != nil {
                    Section {
                        NavigationLink {
                            MobilePluginsView(workspace: workspace)
                        } label: {
                            Label("Plugins", systemImage: "puzzlepiece.extension")
                        }
                    }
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

    /// Where the vault's folder is, as Files names it.
    static func place(of root: URL) -> String {
        let path = root.resolvingSymlinksInPath().path(percentEncoded: false)
        if path.contains("/Mobile Documents/") { return "iCloud Drive" }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .resolvingSymlinksInPath().path(percentEncoded: false)
        if path.hasPrefix(documents) { return UIDevice.current.userInterfaceIdiom == .pad ? "On My iPad" : "On My iPhone" }
        return "Files"
    }

    /// The Files app at the vault's folder.
    static func showInFiles(_ root: URL) {
        if let url = URL(string: "shareddocuments://" + root.path(percentEncoded: true)) { UIApplication.shared.open(url) }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// Settings ▸ Plugins: the vault's plugins, on or off, and their settings
/// while they run.
struct MobilePluginsView: View {
    @Bindable var workspace: MobileWorkspace

    var body: some View {
        let version = workspace.pluginsVersion
        let manager = workspace.plugins
        Form {
            Section {
            } footer: {
                Text("A vault’s plugins are in its .konijn/plugins folder. Turning one on or off, and its settings, go with the vault: they are the same on the Mac.")
            }
            ForEach(manager?.entries ?? [], id: \.id) { entry in
                Section {
                    Toggle(isOn: Binding(get: { entry.enabled }, set: { manager?.setEnabled(entry.id, $0) })) {
                        Text(entry.manifest.name)
                        Text(entry.about)
                    }
                    if entry.enabled, entry.status != .running {
                        LabeledContent { EmptyView() } label: { PluginStatusLabel(entry: entry) }
                    }
                    if entry.enabled, entry.status == .running, let manager {
                        ForEach(manager.settings(of: entry.id), id: \.key) { setting in
                            PluginSettingRow(manager: manager, plugin: entry.id, setting: setting, version: version)
                        }
                    }
                }
            }
        }
        .navigationTitle("Plugins")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
