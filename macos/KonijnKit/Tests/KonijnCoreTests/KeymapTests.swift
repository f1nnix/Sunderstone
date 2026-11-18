import Testing
@testable import KonijnCore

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
    #expect(Keymap.overlap("Workspace", "PlannerList"))
    #expect(Keymap.overlap("Editor || FindBar", "FindBar"))
    #expect(!Keymap.overlap("Editor", "PlannerList"))
    #expect(!Keymap.overlap("PlannerList || PlannerFilter", "Editor"))
}

@Test func shortcutsNeedAModifier() {
    func ok(_ k: String, _ id: String) -> Bool { Keymap.acceptable(KeyStroke(parsing: k)!, for: id) }
    #expect(ok("cmd-d", "file.new-note"))
    #expect(ok("shift-cmd-enter", "daily-notes.today"))
    #expect(ok("f2", "file.rename"))
    #expect(!ok("d", "file.new-note"))
    #expect(!ok("shift-d", "daily-notes.today"))
    #expect(ok("space", "planner.toggle-done"))
    #expect(ok("shift-home", "text.select-line-start"))
}

@Test func strongerLayersDisplaceWeakerOnes() {
    let commands = [
        CommandKeys(id: "text.select-line-start", defaults: ["cmd-shift-left", "shift-home"], context: "Editor", isPlugin: false),
        CommandKeys(id: "daily-notes.previous", defaults: ["cmd-shift-left"], context: "Workspace", isPlugin: true),
        CommandKeys(id: "planner.close", defaults: ["escape"], context: "PlannerList || PlannerFilter", isPlugin: false),
        CommandKeys(id: "text.cancel", defaults: ["escape"], context: "Editor", isPlugin: false),
        CommandKeys(id: "file.save", defaults: ["cmd-s"], context: nil, isPlugin: false),
        CommandKeys(id: "greedy.save", defaults: ["cmd-s"], context: "Workspace", isPlugin: true),
    ]
    let b = Keymap.resolve(commands, user: [:])
    func find(_ id: String, _ k: String) -> KeyBinding { b.first { $0.command == id && $0.keys == k }! }
    #expect(!find("text.select-line-start", "cmd-shift-left").active)
    #expect(find("text.select-line-start", "cmd-shift-left").conflict == "daily-notes.previous")
    #expect(find("text.select-line-start", "shift-home").active)
    #expect(find("daily-notes.previous", "cmd-shift-left").active)
    #expect(find("daily-notes.previous", "cmd-shift-left").conflict == "text.select-line-start")
    // Different contexts don't meet.
    #expect(find("planner.close", "escape").active)
    #expect(find("text.cancel", "escape").active)
    // Plugins can't take ⌘S.
    #expect(!find("greedy.save", "cmd-s").active)
    #expect(find("greedy.save", "cmd-s").conflict == "file.save")
    #expect(find("file.save", "cmd-s").active)
    // Layer order.
    #expect(b.map(\.layer) == b.map(\.layer).sorted())
}

@Test func theUserLayerWins() {
    let commands = [
        CommandKeys(id: "daily-notes.today", defaults: ["cmd-shift-enter"], context: "Workspace", isPlugin: true),
        CommandKeys(id: "format.toggle-task", defaults: ["cmd-l", "cmd-enter"], context: "Editor", isPlugin: false),
        CommandKeys(id: "greedy.save", defaults: ["cmd-s"], context: "Workspace", isPlugin: true),
        CommandKeys(id: "file.save", defaults: ["cmd-s"], context: nil, isPlugin: false),
    ]
    let b = Keymap.resolve(commands, user: ["daily-notes.today": ["alt-cmd-enter"], "format.toggle-task": [], "greedy.save": ["cmd-s"]])
    #expect(b.filter { $0.command == "daily-notes.today" }.map(\.keys) == ["alt-cmd-enter"])
    #expect(b.filter { $0.command == "format.toggle-task" }.isEmpty)
    // Only the user can take a protected key.
    #expect(b.first { $0.command == "greedy.save" }!.active)
    #expect(!b.first { $0.command == "file.save" }!.active)
}
