import Testing
@testable import SunderstoneCore

@Test func normalizesLikeTheRustApp() {
    #expect(Shortcut.normalize("shift-cmd-d") == "cmd-shift-d")
    #expect(Shortcut.normalize("cmd-shift-d") == "cmd-shift-d")
    #expect(Shortcut.normalize("cmd-alt-left") == "alt-cmd-left")
    #expect(Shortcut.normalize("shift-cmd-z") == "cmd-shift-z")
    #expect(Shortcut.normalize("cmd--") == "cmd--")
    #expect(Shortcut.normalize("-") == "-")
    #expect(Shortcut.normalize("ctrl-cmd-space") == "ctrl-cmd-space")
    #expect(Shortcut.normalize("cmd-D") == "cmd-shift-d")
    #expect(Shortcut.normalize("f2") == "f2")
    #expect(Shortcut.normalize("cmd-k cmd-s") == "cmd-k cmd-s")
    #expect(Shortcut.normalize("") == nil)
    #expect(Shortcut.normalize("cmd-") == nil)
    #expect(Shortcut.normalize("cmd-a-b") == nil)
}

@Test func displaysInMacOrder() {
    #expect(Shortcut.display("cmd-shift-d") == "⇧⌘D")
    #expect(Shortcut.display("alt-cmd-enter") == "⌥⌘↩")
    #expect(Shortcut.display("ctrl-alt-shift-cmd-left") == "⌃⌥⇧⌘←")
    #expect(Shortcut.display("cmd-[") == "⌘[")
    #expect(Shortcut.display("f2") == "F2")
    #expect(Shortcut.display("fn-f") == "fn F")
}

@Test func contextsOverlap() {
    #expect(Keymap.overlap(nil, "Editor"))
    #expect(Keymap.overlap("Workspace", "FindBar"))
    #expect(Keymap.overlap("Editor || FindBar", "FindBar"))
    #expect(!Keymap.overlap("Editor", "FindBar"))
    #expect(!Keymap.overlap("FindBar", "Editor"))
}

@Test func strongerLayersDisplaceWeakerOnes() {
    let commands = [
        CommandKeys(id: "text.select-line-start", defaults: ["cmd-shift-left", "shift-home"], context: "Editor"),
        CommandKeys(id: "daily-notes.previous", defaults: ["alt-cmd-left"], context: "Workspace"),
        CommandKeys(id: "find.close", defaults: ["escape"], context: "FindBar"),
        CommandKeys(id: "text.cancel", defaults: ["escape"], context: "Editor"),
        CommandKeys(id: "file.save", defaults: ["cmd-s"], context: nil),
    ]
    let b = Keymap.resolve(commands, user: ["daily-notes.previous": ["cmd-shift-left"]])
    func find(_ id: String, _ k: String) -> KeyBinding { b.first { $0.command == id && $0.keys == k }! }
    #expect(!find("text.select-line-start", "cmd-shift-left").active)
    #expect(find("text.select-line-start", "cmd-shift-left").conflict == "daily-notes.previous")
    #expect(find("text.select-line-start", "shift-home").active)
    #expect(find("daily-notes.previous", "cmd-shift-left").active)
    #expect(find("daily-notes.previous", "cmd-shift-left").conflict == "text.select-line-start")
    // Different contexts don't meet.
    #expect(find("find.close", "escape").active)
    #expect(find("text.cancel", "escape").active)
    // Layer order.
    #expect(b.map(\.layer) == b.map(\.layer).sorted())
    #expect(b.last?.layer == .user)
}

@Test func theUserLayerWins() {
    let commands = [
        CommandKeys(id: "daily-notes.today", defaults: ["cmd-shift-enter"], context: "Workspace"),
        CommandKeys(id: "format.toggle-task", defaults: ["cmd-l", "cmd-enter"], context: "Editor"),
        CommandKeys(id: "greedy.save", defaults: [], context: "Workspace"),
        CommandKeys(id: "file.save", defaults: ["cmd-s"], context: nil),
    ]
    let b = Keymap.resolve(commands, user: ["daily-notes.today": ["alt-cmd-enter"], "format.toggle-task": [], "greedy.save": ["cmd-s"]])
    #expect(b.filter { $0.command == "daily-notes.today" }.map(\.keys) == ["alt-cmd-enter"])
    #expect(b.filter { $0.command == "format.toggle-task" }.isEmpty)
    // The user can take any key, a standard one too.
    #expect(b.first { $0.command == "greedy.save" }!.active)
    #expect(!b.first { $0.command == "file.save" }!.active)
}
