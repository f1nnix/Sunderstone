import Foundation
import Testing
@testable import SunderstoneCore

@Test func theIndentFollowsTheSetting() {
    var s = Settings()
    #expect(s.indentUnit == "\t")
    s.indent = "2"
    #expect(s.indentUnit == "  ")
    s.indent = "4"
    #expect(s.indentUnit == "    ")
    s.indent = "nonsense"
    #expect(s.indentUnit == "\t")
}

@Test func theUsersShortcutsComeFromTheSupportFolder() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "sunderstone-support-\(getpid())", directoryHint: .isDirectory)
    try? fm.removeItem(at: dir)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let saved = SupportFolder.root
    SupportFolder.root = dir
    defer { SupportFolder.root = saved }
    #expect(Keymap.loadUser().isEmpty)
    try Data(#"{"text.indent": ["cmd-]"], "format.bold": []}"#.utf8).write(to: dir.appending(path: Keymap.fileName))
    #expect(Keymap.loadUser() == ["text.indent": ["cmd-]"], "format.bold": []])
}
