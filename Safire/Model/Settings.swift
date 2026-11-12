import AppKit
import Observation

extension Notification.Name {
    static let safireThemeChanged = Notification.Name("SafireThemeChanged")
    static let safireEditorSettingsChanged = Notification.Name("SafireEditorSettingsChanged")
    static let safireEmbedLoaded = Notification.Name("SafireEmbedLoaded")
}

enum NewNoteLocation: String, CaseIterable, Identifiable {
    case vaultRoot, currentFolder, specifiedFolder
    var id: String { rawValue }
    var title: String {
        switch self {
        case .vaultRoot: return "Vault folder"
        case .currentFolder: return "Same folder as current file"
        case .specifiedFolder: return "In the folder specified below"
        }
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
}

/// Persistent app settings (UserDefaults-backed).
@Observable
final class AppSettings {
    static let shared = AppSettings()
    @ObservationIgnored private let d = UserDefaults.standard

    // Editor
    var fontSize: Double { didSet { save("fontSize", fontSize); themeChanged() } }
    var fontFamily: String { didSet { save("fontFamily", fontFamily); themeChanged() } }
    var monoFamily: String { didSet { save("monoFamily", monoFamily); themeChanged() } }
    var readableLineLength: Bool { didSet { save("readableLineLength", readableLineLength); editorChanged() } }
    var maxLineWidth: Double { didSet { save("maxLineWidth", maxLineWidth); editorChanged() } }
    var showIndentGuides: Bool { didSet { save("showIndentGuides", showIndentGuides); editorChanged() } }
    var spellcheck: Bool { didSet { save("spellcheck", spellcheck); editorChanged() } }
    var autoPairBrackets: Bool { didSet { save("autoPairBrackets", autoPairBrackets) } }
    var autoPairMarkdown: Bool { didSet { save("autoPairMarkdown", autoPairMarkdown) } }
    var smartLists: Bool { didSet { save("smartLists", smartLists) } }
    var useTabs: Bool { didSet { save("useTabs", useTabs) } }
    var tabSize: Int { didSet { save("tabSize", tabSize); themeChanged() } }
    var defaultEditingMode: String { didSet { save("defaultEditingMode", defaultEditingMode) } }
    var defaultViewIsReading: Bool { didSet { save("defaultViewIsReading", defaultViewIsReading) } }
    var propertiesDisplayRaw: String { didSet { save("propertiesDisplay", propertiesDisplayRaw); themeChanged() } }
    var foldHeading: Bool { didSet { save("foldHeading", foldHeading); editorChanged() } }
    var foldIndent: Bool { didSet { save("foldIndent", foldIndent); editorChanged() } }
    var convertPastedHTML: Bool { didSet { save("convertPastedHTML", convertPastedHTML) } }
    var showInlineTitle: Bool { didSet { save("showInlineTitle", showInlineTitle); editorChanged() } }
    var pagePreviewOnHover: Bool { didSet { save("pagePreviewOnHover", pagePreviewOnHover) } }

    // Files & links
    var newNoteLocationRaw: String { didSet { save("newNoteLocation", newNoteLocationRaw) } }
    var newNoteFolder: String { didSet { save("newNoteFolder", newNoteFolder) } }
    var attachmentFolder: String { didSet { save("attachmentFolder", attachmentFolder) } }
    var useWikilinks: Bool { didSet { save("useWikilinks", useWikilinks) } }
    var autoUpdateLinks: Bool { didSet { save("autoUpdateLinks", autoUpdateLinks) } }
    var confirmDelete: Bool { didSet { save("confirmDelete", confirmDelete) } }
    var showAllFileTypes: Bool { didSet { save("showAllFileTypes", showAllFileTypes) } }

    // Core plugins
    var dailyNoteFolder: String { didSet { save("dailyNoteFolder", dailyNoteFolder) } }
    var dailyNoteFormat: String { didSet { save("dailyNoteFormat", dailyNoteFormat) } }
    var dailyNoteTemplate: String { didSet { save("dailyNoteTemplate", dailyNoteTemplate) } }
    var templatesFolder: String { didSet { save("templatesFolder", templatesFolder) } }
    var templateDateFormat: String { didSet { save("templateDateFormat", templateDateFormat) } }
    var templateTimeFormat: String { didSet { save("templateTimeFormat", templateTimeFormat) } }

    // Appearance
    var appearanceRaw: String { didSet { save("appearance", appearanceRaw); applyAppearance() } }
    var showStatusBar: Bool { didSet { save("showStatusBar", showStatusBar) } }

    var propertiesDisplay: PropertiesDisplay {
        get { PropertiesDisplay(rawValue: propertiesDisplayRaw) ?? .visible }
        set { propertiesDisplayRaw = newValue.rawValue }
    }
    var newNoteLocation: NewNoteLocation {
        get { NewNoteLocation(rawValue: newNoteLocationRaw) ?? .vaultRoot }
        set { newNoteLocationRaw = newValue.rawValue }
    }
    var appearance: AppearanceMode {
        get { AppearanceMode(rawValue: appearanceRaw) ?? .system }
        set { appearanceRaw = newValue.rawValue }
    }
    var defaultMode: EditorMode {
        if defaultViewIsReading { return .reading }
        return defaultEditingMode == "source" ? .source : .live
    }

    private init() {
        let d = UserDefaults.standard
        func b(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
        func s(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }
        func n(_ k: String, _ def: Double) -> Double { d.object(forKey: k) == nil ? def : d.double(forKey: k) }
        fontSize = n("fontSize", 16)
        fontFamily = s("fontFamily", "System")
        monoFamily = s("monoFamily", "System")
        readableLineLength = b("readableLineLength", true)
        maxLineWidth = n("maxLineWidth", 720)
        showIndentGuides = b("showIndentGuides", true)
        spellcheck = b("spellcheck", true)
        autoPairBrackets = b("autoPairBrackets", true)
        autoPairMarkdown = b("autoPairMarkdown", true)
        smartLists = b("smartLists", true)
        useTabs = b("useTabs", true)
        tabSize = d.object(forKey: "tabSize") == nil ? 4 : d.integer(forKey: "tabSize")
        defaultEditingMode = s("defaultEditingMode", "live")
        defaultViewIsReading = b("defaultViewIsReading", false)
        propertiesDisplayRaw = s("propertiesDisplay", "visible")
        foldHeading = b("foldHeading", true)
        foldIndent = b("foldIndent", true)
        convertPastedHTML = b("convertPastedHTML", true)
        showInlineTitle = b("showInlineTitle", true)
        pagePreviewOnHover = b("pagePreviewOnHover", true)
        newNoteLocationRaw = s("newNoteLocation", "vaultRoot")
        newNoteFolder = s("newNoteFolder", "")
        attachmentFolder = s("attachmentFolder", "")
        useWikilinks = b("useWikilinks", true)
        autoUpdateLinks = b("autoUpdateLinks", true)
        confirmDelete = b("confirmDelete", true)
        showAllFileTypes = b("showAllFileTypes", false)
        dailyNoteFolder = s("dailyNoteFolder", "")
        dailyNoteFormat = s("dailyNoteFormat", "yyyy-MM-dd")
        dailyNoteTemplate = s("dailyNoteTemplate", "")
        templatesFolder = s("templatesFolder", "Templates")
        templateDateFormat = s("templateDateFormat", "yyyy-MM-dd")
        templateTimeFormat = s("templateTimeFormat", "HH:mm")
        appearanceRaw = s("appearance", "system")
        showStatusBar = b("showStatusBar", true)
    }

    private func save(_ key: String, _ value: Any) { d.set(value, forKey: key) }

    private func themeChanged() {
        DispatchQueue.main.async { ThemeStore.shared.rebuild() }
    }

    private func editorChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .safireEditorSettingsChanged, object: nil) }
    }

    func applyAppearance() {
        switch appearance {
        case .system: NSApp?.appearance = nil
        case .light: NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Holds the current editor theme built from settings.
final class ThemeStore {
    static let shared = ThemeStore()
    private(set) var theme: EditorTheme

    private init() {
        theme = ThemeStore.makeTheme()
    }

    static func makeTheme() -> EditorTheme {
        let s = AppSettings.shared
        return EditorTheme(fontSize: CGFloat(s.fontSize), fontFamily: s.fontFamily, monoFamily: s.monoFamily, tabSize: s.tabSize)
    }

    func rebuild() {
        theme = ThemeStore.makeTheme()
        NotificationCenter.default.post(name: .safireThemeChanged, object: nil)
    }
}
