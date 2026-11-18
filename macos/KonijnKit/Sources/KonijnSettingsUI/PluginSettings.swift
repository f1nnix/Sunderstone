// A plugin's settings as rows (each declared setting by its kind), and its
// state, for Settings ▸ Plugins on the Mac and on iOS.

public import SwiftUI
public import KonijnPlugins

/// One declared plugin setting.
public struct PluginSettingRow: View {
    let manager: PluginManager
    let plugin: String
    let setting: PluginSetting
    /// Bumped when the manager's entries change (the row reads afresh).
    let version: Int

    public init(manager: PluginManager, plugin: String, setting: PluginSetting, version: Int) {
        self.manager = manager
        self.plugin = plugin
        self.setting = setting
        self.version = version
    }

    var value: JSONValue { manager.settingValue(plugin, setting.key) }

    var string: String { if case .string(let s) = value { s } else { "" } }
    var number: Double { if case .number(let n) = value { n } else { 0 } }

    public var body: some View {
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
                let binding = Binding(
                    get: { string },
                    set: { manager.setSetting(plugin, setting.key, .string($0.trimmingCharacters(in: .whitespaces))) })
                #if os(iOS)
                // (iOS shows a form's text field without its label.)
                LabeledContent {
                    TextField(setting.title, text: binding, prompt: setting.placeholder.map { Text($0) })
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } label: { label }
                #else
                TextField(text: binding, prompt: setting.placeholder.map { Text($0) }) { label }
                #endif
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

/// The plugin's state: "Running", "Starting…", "Off", or "Stopped" with
/// why (in red).
public struct PluginStatusLabel: View {
    let entry: PluginEntry

    public init(entry: PluginEntry) {
        self.entry = entry
    }

    public var body: some View {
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
