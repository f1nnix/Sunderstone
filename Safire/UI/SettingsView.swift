import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            EditorSettings().tabItem { Label("Editor", systemImage: "pencil.line") }
            FilesSettings().tabItem { Label("Files & links", systemImage: "folder") }
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }
            PluginSettings().tabItem { Label("Core plugins", systemImage: "puzzlepiece.extension") }
        }
        .frame(width: 560, height: 520)
    }
}

private struct EditorSettings: View {
    @Bindable var s = AppSettings.shared

    var body: some View {
        Form {
            Section("Behavior") {
                Picker("Default view for new tabs", selection: $s.defaultViewIsReading) {
                    Text("Editing view").tag(false)
                    Text("Reading view").tag(true)
                }
                Picker("Default editing mode", selection: $s.defaultEditingMode) {
                    Text("Live Preview").tag("live")
                    Text("Source mode").tag("source")
                }
                Picker("Properties in document", selection: Binding(get: { s.propertiesDisplay }, set: { s.propertiesDisplay = $0 })) {
                    Text("Visible").tag(PropertiesDisplay.visible)
                    Text("Hidden").tag(PropertiesDisplay.hidden)
                    Text("Source").tag(PropertiesDisplay.source)
                }
                Toggle("Show inline title", isOn: $s.showInlineTitle)
                Toggle("Readable line length", isOn: $s.readableLineLength)
                if s.readableLineLength {
                    Slider(value: $s.maxLineWidth, in: 480...1200, step: 20) { Text("Max line width: \(Int(s.maxLineWidth)) pt") }
                }
                Toggle("Spellcheck", isOn: $s.spellcheck)
                Toggle("Page preview on ⌘-hover", isOn: $s.pagePreviewOnHover)
            }
            Section("Display") {
                Toggle("Fold heading", isOn: $s.foldHeading)
                Toggle("Fold indent", isOn: $s.foldIndent)
                Toggle("Show indentation guides", isOn: $s.showIndentGuides)
            }
            Section("Advanced") {
                Toggle("Auto pair brackets", isOn: $s.autoPairBrackets)
                Toggle("Auto pair Markdown syntax", isOn: $s.autoPairMarkdown)
                Toggle("Smart lists", isOn: $s.smartLists)
                Toggle("Indent using tabs", isOn: $s.useTabs)
                Stepper("Indent visual width: \(s.tabSize)", value: $s.tabSize, in: 2...8)
                Toggle("Convert pasted HTML to Markdown", isOn: $s.convertPastedHTML)
            }
        }
        .formStyle(.grouped)
    }
}

private struct FilesSettings: View {
    @Bindable var s = AppSettings.shared

    var body: some View {
        Form {
            Section("Files") {
                Toggle("Confirm file deletion", isOn: $s.confirmDelete)
                Toggle("Show all file types", isOn: $s.showAllFileTypes)
                Picker("Default location for new notes", selection: Binding(get: { s.newNoteLocation }, set: { s.newNoteLocation = $0 })) {
                    ForEach(NewNoteLocation.allCases) { Text($0.title).tag($0) }
                }
                if s.newNoteLocation == .specifiedFolder {
                    TextField("Folder to create new notes in", text: $s.newNoteFolder)
                }
            }
            Section("Links") {
                Toggle("Automatically update internal links", isOn: $s.autoUpdateLinks)
                Toggle("Use [[Wikilinks]]", isOn: $s.useWikilinks)
            }
            Section("Attachments") {
                TextField("Attachment folder path", text: $s.attachmentFolder, prompt: Text("/ (vault root), ./ (same folder), or a path"))
                Text("Use “./” for the current note's folder, “./assets” for a subfolder under it, or a vault path like “Attachments”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AppearanceSettings: View {
    @Bindable var s = AppSettings.shared

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Base color scheme", selection: Binding(get: { s.appearance }, set: { s.appearance = $0 })) {
                    Text("Adapt to system").tag(AppearanceMode.system)
                    Text("Light").tag(AppearanceMode.light)
                    Text("Dark").tag(AppearanceMode.dark)
                }
                Toggle("Show status bar", isOn: $s.showStatusBar)
            }
            Section("Font") {
                Picker("Text font", selection: $s.fontFamily) {
                    Text("System (SF Pro)").tag("System")
                    Text("Serif (New York)").tag("Serif")
                    ForEach(["Avenir Next", "Charter", "Georgia", "Helvetica Neue", "Iowan Old Style", "Palatino"], id: \.self) { Text($0).tag($0) }
                }
                Picker("Monospace font", selection: $s.monoFamily) {
                    Text("System (SF Mono)").tag("System")
                    ForEach(["Menlo", "Monaco", "Courier New"], id: \.self) { Text($0).tag($0) }
                }
                Slider(value: $s.fontSize, in: 11...28, step: 1) { Text("Font size: \(Int(s.fontSize))") }
            }
        }
        .formStyle(.grouped)
    }
}

private struct PluginSettings: View {
    @Bindable var s = AppSettings.shared

    var body: some View {
        Form {
            Section("Daily notes") {
                TextField("Date format", text: $s.dailyNoteFormat, prompt: Text("yyyy-MM-dd"))
                TextField("New file location", text: $s.dailyNoteFolder, prompt: Text("Vault root"))
                TextField("Template file location", text: $s.dailyNoteTemplate, prompt: Text("Templates/Daily"))
            }
            Section("Templates") {
                TextField("Template folder location", text: $s.templatesFolder)
                TextField("Date format", text: $s.templateDateFormat)
                TextField("Time format", text: $s.templateTimeFormat)
                Text("Variables: {{title}}, {{date}}, {{time}}, {{date:YYYY-MM-DD}}").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
