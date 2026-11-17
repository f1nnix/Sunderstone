import Foundation
import Testing
@testable import SafireCore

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
}
