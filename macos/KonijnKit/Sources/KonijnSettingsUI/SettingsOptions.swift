// Settings rows both apps show, in the same words: the Mac's Settings
// window and the iOS app's Settings put them in their own pages and
// sections (docs/spec-app.md §4.4).

public import SwiftUI
public import KonijnCore
import KonijnEditor

/// Theme, text size, line length, headings (Appearance).
public struct AppearanceOptions: View {
    @Binding var settings: KonijnCore.Settings

    public init(settings: Binding<KonijnCore.Settings>) {
        _settings = settings
    }

    public var body: some View {
        Picker("Theme", selection: $settings.theme) {
            Text("Match System").tag("system")
            Text("Light").tag("light")
            Text("Dark").tag("dark")
        }
        Picker(selection: $settings.textScale) {
            ForEach(textScaleSteps, id: \.self) { s in
                Text("\(Int((s * 100).rounded()))%").tag(s)
            }
        } label: {
            Text("Text size")
        }
        Toggle("Readable line length", isOn: $settings.readableLineLength)
        Toggle("Serif headings", isOn: $settings.serifHeadings)
    }
}

/// Brackets and indentation (Editor).
public struct EditingOptions: View {
    @Binding var settings: KonijnCore.Settings

    public init(settings: Binding<KonijnCore.Settings>) {
        _settings = settings
    }

    public var body: some View {
        Toggle("Auto-pair brackets", isOn: $settings.autoPair)
        Picker("Indent with", selection: $settings.indent) {
            Text("Tabs").tag("tab")
            Text("4 spaces").tag("4")
            Text("2 spaces").tag("2")
        }
    }
}

/// Where New Note puts the note (General).
public struct NewNotesPicker: View {
    @Binding var settings: KonijnCore.Settings

    public init(settings: Binding<KonijnCore.Settings>) {
        _settings = settings
    }

    public var body: some View {
        Picker("New notes", selection: $settings.newNoteLocation) {
            Text("In the current folder").tag("current")
            Text("In the vault root").tag("root")
        }
    }
}
