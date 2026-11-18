import Foundation
import Testing
@testable import KonijnCore

@Test func readsTheRustSettingsFile() throws {
    let json = """
    {
      "vault": "/Users/me/Notes",
      "theme": "dark",
      "text_scale": 1.1,
      "readable_line_length": false,
      "default_view": "reading",
      "auto_pair": true,
      "indent": "2",
      "new_note_location": "root",
      "attachments_folder": "Files",
      "reminders_sync": false,
      "planner_calendar": true
    }
    """
    let s = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
    #expect(s.vault == "/Users/me/Notes")
    #expect(s.theme == "dark")
    #expect(s.textScale == 1.1)
    #expect(!s.readableLineLength)
    #expect(s.opensInReading)
    #expect(s.indentUnit == "  ")
    #expect(s.attachmentsFolder == "Files")
    #expect(!s.remindersSync)
}

@Test func missingKeysKeepDefaults() throws {
    let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"theme": "light"}"#.utf8))
    #expect(s.theme == "light")
    #expect(s.vault == nil)
    #expect(s.autoPair)
    #expect(s.indentUnit == "\t")
    #expect(s.attachmentsFolder == "Attachments")
    #expect(s.attachmentLocation == "note")
    #expect(s.plannerShowDone)
}

@Test func roundTripsWithSnakeCaseKeys() throws {
    var s = Settings()
    s.vault = "/v"
    let data = try JSONEncoder().encode(s)
    let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
    #expect(keys.contains("text_scale"))
    #expect(keys.contains("planner_calendar"))
    #expect(keys.contains("planner_show_done"))
    #expect(try JSONDecoder().decode(Settings.self, from: data) == s)
}

@Test func readsTheRustStateFile() throws {
    let json = """
    {"last_vault": "/v", "last_notes": {"/v": "/v/a.md"}, "sidebar_visible": false, "sidebar_width": 300.0, "text_scale": 1.0}
    """
    let st = try JSONDecoder().decode(AppState.self, from: Data(json.utf8))
    #expect(st.lastVault == "/v")
    #expect(st.lastNote(for: URL(filePath: "/v")) == "/v/a.md")
    #expect(!st.sidebarVisible)
    #expect(st.sidebarWidth == 300)
    #expect(st.tabs(for: URL(filePath: "/v")).isEmpty)
}

@Test func aVaultsTabsAreKeptInOrder() throws {
    var st = AppState()
    let v = URL(filePath: "/v")
    st.setTabs([URL(filePath: "/v/b.md"), URL(filePath: "/v/a.md")], for: v)
    let back = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(st))
    #expect(back.tabs(for: v).map(\.lastPathComponent) == ["b.md", "a.md"])
    // One tab is just the last note.
    st.setTabs([URL(filePath: "/v/a.md")], for: v)
    #expect(st.tabs(for: v).isEmpty)
}

@Test func theFirstLaunchAfterTheRenameCopiesTheOldFolder() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appending(path: "konijn-support-\(getpid())", directoryHint: .isDirectory)
    try? fm.removeItem(at: base)
    let legacy = base.appending(path: "Safire"), current = base.appending(path: "Konijn")
    try fm.createDirectory(at: legacy.appending(path: "Reminders"), withIntermediateDirectories: true)
    try Data(#"{"vault":"/v"}"#.utf8).write(to: legacy.appending(path: "settings.json"))
    try Data("{}".utf8).write(to: legacy.appending(path: "Reminders/abc.json"))
    SupportFolder.adoptLegacyFolder(into: current, from: [base.appending(path: "Larch"), legacy])
    #expect(try String(contentsOf: current.appending(path: "settings.json"), encoding: .utf8) == #"{"vault":"/v"}"#)
    #expect(fm.fileExists(atPath: current.appending(path: "Reminders/abc.json").path))
    #expect(fm.fileExists(atPath: legacy.appending(path: "settings.json").path))
    // Once the new folder exists, it is left alone.
    try Data(#"{"vault":"/w"}"#.utf8).write(to: current.appending(path: "settings.json"))
    SupportFolder.adoptLegacyFolder(into: current, from: [legacy])
    #expect(try String(contentsOf: current.appending(path: "settings.json"), encoding: .utf8) == #"{"vault":"/w"}"#)
    try? fm.removeItem(at: base)
}

@Test func theOldPreferencesCarryOverOnce() throws {
    let suite = "konijn.test.defaults.\(getpid())", old = "konijn.test.legacy.\(getpid())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.setPersistentDomain([
        "NSWindow Frame SafireMain": "0 0 800 600", "NSSplitView Subview Frames SafireSplit": ["a"],
        "SafireSpellChecking": false, "SomethingElse": 1,
    ], forName: old)
    defaults.set("kept", forKey: "NSWindow Frame KonijnMain")
    SupportFolder.adoptLegacyDefaults(defaults, from: [old])
    #expect(defaults.string(forKey: "NSWindow Frame KonijnMain") == "kept")
    #expect(defaults.array(forKey: "NSSplitView Subview Frames KonijnSplit") as? [String] == ["a"])
    #expect(defaults.object(forKey: "KonijnSpellChecking") as? Bool == false)
    #expect(defaults.object(forKey: "SomethingElse") == nil)
    defaults.removeObject(forKey: "KonijnSpellChecking")
    SupportFolder.adoptLegacyDefaults(defaults, from: [old])
    #expect(defaults.object(forKey: "KonijnSpellChecking") == nil)
    defaults.removePersistentDomain(forName: old)
    defaults.removePersistentDomain(forName: suite)
}

@Test func theLastNamesFolderIsTheOneCopied() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appending(path: "konijn-support-both-\(getpid())", directoryHint: .isDirectory)
    try? fm.removeItem(at: base)
    let larch = base.appending(path: "Larch"), safire = base.appending(path: "Safire"), current = base.appending(path: "Konijn")
    for (dir, vault) in [(larch, "/larch"), (safire, "/safire")] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"vault":"\#(vault)"}"#.utf8).write(to: dir.appending(path: "settings.json"))
    }
    SupportFolder.adoptLegacyFolder(into: current, from: [larch, safire])
    #expect(try String(contentsOf: current.appending(path: "settings.json"), encoding: .utf8) == #"{"vault":"/larch"}"#)
    try? fm.removeItem(at: base)
}

@Test func theNewerNamesPreferencesWin() throws {
    let suite = "konijn.test.defaults2.\(getpid())"
    let larch = "konijn.test.larch.\(getpid())", safire = "konijn.test.safire.\(getpid())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.setPersistentDomain(["NSWindow Frame LarchMain": "larch", "LarchAdoptedLegacyDefaults": true], forName: larch)
    defaults.setPersistentDomain(["NSWindow Frame SafireMain": "safire", "SafireSpellChecking": true], forName: safire)
    SupportFolder.adoptLegacyDefaults(defaults, from: [larch, safire])
    #expect(defaults.string(forKey: "NSWindow Frame KonijnMain") == "larch")
    #expect(defaults.object(forKey: "KonijnSpellChecking") as? Bool == true)
    for d in [larch, safire, suite] { defaults.removePersistentDomain(forName: d) }
}
