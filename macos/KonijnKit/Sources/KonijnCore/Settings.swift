// User settings and small app state, persisted as JSON in
// ~/Library/Application Support/Konijn/ in the format the Rust app (called
// Safire) wrote to ~/Library/Application Support/Safire/ (settings.json,
// state.json); the first launch copies the folder of the app's last name
// (Larch, else Safire).

public import Foundation

/// The folder Konijn keeps its files in.
public enum SupportFolder {
    /// Scripted and test runs keep their settings, state and shortcuts to
    /// themselves: nothing is saved over the user's.
    nonisolated(unsafe) public static var ephemeral = false

    /// Overridden in tests.
    nonisolated(unsafe) public static var root: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Konijn", directoryHint: .isDirectory)

    /// The names the app had before, newest first: Larch (November 2026),
    /// and Safire (the Rust app, and the Swift app at first).
    public static let legacyNames = ["Larch", "Safire"]

    /// Where the app kept its files under those names, newest first.
    public static var legacyRoots: [URL] {
        legacyNames.map { root.deletingLastPathComponent().appending(path: $0, directoryHint: .isDirectory) }
    }

    /// The bundle ids it had, newest first, whose preferences carry over.
    public static let legacyDefaultsDomains = ["md.larch.Larch", "app.safire.Safire"]

    /// On the first launch after a rename: copy the newest old folder
    /// there is (vault, settings, shortcuts, the Reminders sync's records),
    /// so everything carries on. The old folder is left as it was. Nothing
    /// in scripted and test runs, and nothing once the new folder exists.
    public static func adoptLegacyFolder(into target: URL = root, from legacy: [URL] = legacyRoots) {
        let fm = FileManager.default
        guard !ephemeral, !fm.fileExists(atPath: target.path(percentEncoded: false)),
              let found = legacy.first(where: { fm.fileExists(atPath: $0.path(percentEncoded: false)) }) else { return }
        try? fm.copyItem(at: found, to: target)
    }

    /// Once: the old apps' window frames, sidebar widths and spelling
    /// choice (their preferences domains), under today's names; a newer
    /// name's value wins over an older one's.
    public static func adoptLegacyDefaults(_ defaults: UserDefaults = .standard, from domains: [String] = legacyDefaultsDomains) {
        let done = "KonijnAdoptedLegacyDefaults"
        guard !ephemeral, !defaults.bool(forKey: done) else { return }
        defaults.set(true, forKey: done)
        let kept = ["NSWindow Frame ", "NSSplitView Subview Frames "] + legacyNames
        for domain in domains {
            guard let old = defaults.persistentDomain(forName: domain) else { continue }
            for (key, value) in old where kept.contains(where: key.hasPrefix) && !key.hasSuffix("AdoptedLegacyDefaults") {
                let renamed = legacyNames.reduce(key) { $0.replacingOccurrences(of: $1, with: "Konijn") }
                if defaults.object(forKey: renamed) == nil { defaults.set(value, forKey: renamed) }
            }
        }
    }

    public static func file(_ name: String) -> URL {
        root.appending(path: name, directoryHint: .notDirectory)
    }

    /// Read a JSON file, or nil if it is missing or unreadable.
    public static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Write a JSON file atomically (unless ephemeral).
    public static func save<T: Encodable>(_ value: T, to name: String) {
        guard !ephemeral else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: file(name), options: .atomic)
    }
}

public struct Settings: Codable, Equatable, Sendable {
    /// The vault opened at launch.
    public var vault: String?
    /// "system" | "light" | "dark"
    public var theme: String = "system"
    /// Text zoom, 1.0 = actual size.
    public var textScale: Double = 1.0
    /// Limit the text column to a comfortable reading width.
    public var readableLineLength = true
    /// "editing" | "reading": the view notes open in.
    public var defaultView = "editing"
    public var autoPair = true
    /// "tab" | "2" | "4"
    public var indent = "tab"
    /// "current" (the open note's folder) | "root"
    public var newNoteLocation = "current"
    /// Where pasted and dropped files go: "note" (the note's own folder),
    /// "folder" (`attachmentsFolder`, relative to the vault) or "subfolder"
    /// (`attachmentsFolder` inside the note's folder), as Obsidian offers.
    public var attachmentLocation = "note"
    /// The folder for "folder" and "subfolder".
    public var attachmentsFolder = "Attachments"
    /// Mirror tasks that have a day into Apple Reminders, both ways.
    public var remindersSync = true
    /// Show calendar events in the planner.
    public var plannerCalendar = true
    /// Show reminders that weren't made from notes in the planner.
    public var plannerReminders = false
    /// Show tasks and reminders that are done in the planner's days.
    public var plannerShowDone = true
    /// The note title and headings 1–3 in New York (the system serif).
    public var serifHeadings = true
    /// Vault path → its colour (a system colour's name: "blue", "purple"…),
    /// which tints the sidebar's glass, as Crest's Spaces do.
    public var vaultColors: [String: String] = [:]

    public init() {}

    enum CodingKeys: String, CodingKey {
        case vault, theme
        case textScale = "text_scale"
        case readableLineLength = "readable_line_length"
        case defaultView = "default_view"
        case autoPair = "auto_pair"
        case indent
        case newNoteLocation = "new_note_location"
        case attachmentLocation = "attachment_location"
        case attachmentsFolder = "attachments_folder"
        case remindersSync = "reminders_sync"
        case plannerCalendar = "planner_calendar"
        case plannerReminders = "planner_reminders"
        case plannerShowDone = "planner_show_done"
        case serifHeadings = "serif_headings"
        case vaultColors = "vault_colors"
    }

    /// Missing keys keep their defaults (older files, hand edits).
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        vault = try c.decodeIfPresent(String.self, forKey: .vault)
        theme = (try? c.decodeIfPresent(String.self, forKey: .theme)) ?? d.theme
        textScale = (try? c.decodeIfPresent(Double.self, forKey: .textScale)) ?? d.textScale
        readableLineLength = (try? c.decodeIfPresent(Bool.self, forKey: .readableLineLength)) ?? d.readableLineLength
        defaultView = (try? c.decodeIfPresent(String.self, forKey: .defaultView)) ?? d.defaultView
        autoPair = (try? c.decodeIfPresent(Bool.self, forKey: .autoPair)) ?? d.autoPair
        indent = (try? c.decodeIfPresent(String.self, forKey: .indent)) ?? d.indent
        newNoteLocation = (try? c.decodeIfPresent(String.self, forKey: .newNoteLocation)) ?? d.newNoteLocation
        attachmentLocation = (try? c.decodeIfPresent(String.self, forKey: .attachmentLocation)) ?? d.attachmentLocation
        attachmentsFolder = (try? c.decodeIfPresent(String.self, forKey: .attachmentsFolder)) ?? d.attachmentsFolder
        remindersSync = (try? c.decodeIfPresent(Bool.self, forKey: .remindersSync)) ?? d.remindersSync
        plannerCalendar = (try? c.decodeIfPresent(Bool.self, forKey: .plannerCalendar)) ?? d.plannerCalendar
        plannerReminders = (try? c.decodeIfPresent(Bool.self, forKey: .plannerReminders)) ?? d.plannerReminders
        plannerShowDone = (try? c.decodeIfPresent(Bool.self, forKey: .plannerShowDone)) ?? d.plannerShowDone
        serifHeadings = (try? c.decodeIfPresent(Bool.self, forKey: .serifHeadings)) ?? d.serifHeadings
        vaultColors = (try? c.decodeIfPresent([String: String].self, forKey: .vaultColors)) ?? d.vaultColors
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        // `null` like serde writes it, so the key stays visible in the file.
        try c.encode(vault, forKey: .vault)
        try c.encode(theme, forKey: .theme)
        try c.encode(textScale, forKey: .textScale)
        try c.encode(readableLineLength, forKey: .readableLineLength)
        try c.encode(defaultView, forKey: .defaultView)
        try c.encode(autoPair, forKey: .autoPair)
        try c.encode(indent, forKey: .indent)
        try c.encode(newNoteLocation, forKey: .newNoteLocation)
        try c.encode(attachmentLocation, forKey: .attachmentLocation)
        try c.encode(attachmentsFolder, forKey: .attachmentsFolder)
        try c.encode(remindersSync, forKey: .remindersSync)
        try c.encode(plannerCalendar, forKey: .plannerCalendar)
        try c.encode(plannerReminders, forKey: .plannerReminders)
        try c.encode(plannerShowDone, forKey: .plannerShowDone)
        try c.encode(serifHeadings, forKey: .serifHeadings)
        try c.encode(vaultColors, forKey: .vaultColors)
    }

    public static func load() -> Settings {
        if let s = SupportFolder.load(Settings.self, from: "settings.json") { return s }
        // First run with settings: carry over what older builds kept in state.json.
        let legacy = AppState.load()
        var s = Settings()
        s.vault = legacy.lastVault
        s.textScale = legacy.textScale
        return s
    }

    public func save() {
        SupportFolder.save(self, to: "settings.json")
    }

    /// The text one level of indentation inserts.
    public var indentUnit: String {
        switch indent {
        case "2": "  "
        case "4": "    "
        default: "\t"
        }
    }

    public var opensInReading: Bool { defaultView == "reading" }
}

/// Small persisted state: last vault, last note per vault, sidebar.
public struct AppState: Codable, Equatable, Sendable {
    public var lastVault: String?
    /// Vault path → the note last open in it.
    public var lastNotes: [String: String] = [:]
    /// Vault path → the notes open in its tabs, in order.
    public var openTabs: [String: [String]] = [:]
    public var sidebarVisible = true
    public var sidebarWidth: Double = 250
    public var textScale: Double = 1.0

    public init() {}

    enum CodingKeys: String, CodingKey {
        case lastVault = "last_vault"
        case lastNotes = "last_notes"
        case openTabs = "open_tabs"
        case sidebarVisible = "sidebar_visible"
        case sidebarWidth = "sidebar_width"
        case textScale = "text_scale"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppState()
        lastVault = try? c.decodeIfPresent(String.self, forKey: .lastVault)
        lastNotes = (try? c.decodeIfPresent([String: String].self, forKey: .lastNotes)) ?? d.lastNotes
        openTabs = (try? c.decodeIfPresent([String: [String]].self, forKey: .openTabs)) ?? d.openTabs
        sidebarVisible = (try? c.decodeIfPresent(Bool.self, forKey: .sidebarVisible)) ?? d.sidebarVisible
        sidebarWidth = (try? c.decodeIfPresent(Double.self, forKey: .sidebarWidth)) ?? d.sidebarWidth
        textScale = (try? c.decodeIfPresent(Double.self, forKey: .textScale)) ?? d.textScale
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(lastVault, forKey: .lastVault)
        try c.encode(lastNotes, forKey: .lastNotes)
        try c.encode(openTabs, forKey: .openTabs)
        try c.encode(sidebarVisible, forKey: .sidebarVisible)
        try c.encode(sidebarWidth, forKey: .sidebarWidth)
        try c.encode(textScale, forKey: .textScale)
    }

    public static func load() -> AppState {
        SupportFolder.load(AppState.self, from: "state.json") ?? AppState()
    }

    public func save() {
        SupportFolder.save(self, to: "state.json")
    }

    public func lastNote(for vault: URL) -> String? {
        lastNotes[vault.path(percentEncoded: false)]
    }

    public mutating func setLastNote(_ note: URL, for vault: URL) {
        lastNotes[vault.path(percentEncoded: false)] = note.path(percentEncoded: false)
    }

    /// The notes open in the vault's tabs (none saved: none).
    public func tabs(for vault: URL) -> [URL] {
        (openTabs[vault.path(percentEncoded: false)] ?? []).map { URL(filePath: $0) }
    }

    /// One tab (or none) isn't worth keeping: the last note says it all.
    public mutating func setTabs(_ notes: [URL], for vault: URL) {
        let key = vault.path(percentEncoded: false)
        if notes.count > 1 { openTabs[key] = notes.map { $0.path(percentEncoded: false) } } else { openTabs[key] = nil }
    }
}
