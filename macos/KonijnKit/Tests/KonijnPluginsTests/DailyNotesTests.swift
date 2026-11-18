// The built-in Daily Notes plugin, end to end against the fake app
// (docs/spec-app.md §8.5).

import Foundation
import Testing
import KonijnMarkdown
@testable import KonijnPlugins

private func formatted(_ day: String, _ pattern: String) -> String {
    let d = LocalDate(day)!
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.dateFormat = pattern
    return f.string(from: Calendar.current.date(from: d.dateComponents)!)
}

private func setDates(_ url: URL, created: Date? = nil, modified: Date? = nil) {
    var attrs: [FileAttributeKey: Any] = [:]
    if let created { attrs[.creationDate] = created }
    if let modified { attrs[.modificationDate] = modified }
    try! FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
}

@MainActor
private func dailyRig(_ name: String = #function) async throws -> Rig {
    let rig = Rig(name, builtins: BuiltinPlugin.bundled, timeLimit: 5)
    write("# {{title}}\n{{date:dddd}} {{date}} {{time:YYYY}}\n", to: rig.url("templates/Daily Note Template.md"))
    try await rig.start("daily-notes")
    guard await until({ rig.app.commands.count == 11 }) else { throw TestFailure("commands: \(rig.app.commands.map(\.id))") }
    return rig
}

@MainActor
private func run(_ rig: Rig, _ command: String, until condition: () -> Bool) async -> Bool {
    guard rig.manager.runPluginCommand("daily-notes.\(command)", source: .palette) else { return false }
    return await until(condition)
}

@MainActor @Test func dailyNotesRegistersItsCommands() async throws {
    let rig = try await dailyRig()
    let byID = Dictionary(uniqueKeysWithValues: rig.app.commands.map { ($0.id, $0) })
    let today = try #require(byID["daily-notes.today"])
    #expect(today.name == "Today’s Note")
    #expect(today.pluginName == "Daily Notes")
    #expect(today.hotkeys == ["cmd-shift-enter"])
    #expect(today.menus == [PluginMenuPlacement(menu: "Go", group: "daily")])
    #expect(today.when == .vault)
    #expect(byID["daily-notes.previous"]?.hotkeys == ["alt-cmd-left"])
    #expect(byID["daily-notes.next"]?.hotkeys == ["alt-cmd-right"])
    #expect(byID["daily-notes.pick"]?.hotkeys == [])
    #expect(byID["daily-notes.new-block"]?.menus == [PluginMenuPlacement(menu: "File", group: "daily")])
    #expect(byID["daily-notes.new-block"]?.hotkeys == ["cmd-shift-m"])
    #expect(byID["daily-notes.resume-block"]?.hotkeys == ["cmd-shift-j"])
    #expect(byID["daily-notes.resume-block"]?.menus == [PluginMenuPlacement(menu: "Go", group: "blocks")])
    #expect(byID["daily-notes.previous-block"]?.when == .note)
    #expect(byID["daily-notes.next-block"]?.when == .note)
    #expect(byID["daily-notes.extract-block"]?.hotkeys == ["alt-cmd-x"])
    #expect(byID["daily-notes.extract-block"]?.when == .editor)
    #expect(byID["daily-notes.extract-block"]?.menus == [PluginMenuPlacement(menu: "Edit", group: "daily")])
    #expect(byID["daily-notes.schedule-today"]?.menus == [PluginMenuPlacement(menu: "Format", group: "schedule")])
    #expect(byID["daily-notes.push-day"]?.when == .editor)
    #expect(rig.app.commands.allSatisfy { !$0.hidden && $0.enabled && !$0.checked })
    // Each has an icon for the iOS bar.
    #expect(today.icon == "calendar")
    #expect(byID["daily-notes.new-block"]?.icon == "note.text.badge.plus")
    #expect(rig.app.commands.allSatisfy { $0.icon != nil })
    // Its settings, declared in order.
    let settings = rig.manager.settings(of: "daily-notes")
    #expect(settings.map(\.key) == ["folder", "format", "template"])
    #expect(settings.map(\.kind) == [.folder, .text, .text])
    #expect(settings[2].type == "note")
    #expect(rig.manager.settingValue("daily-notes", "format") == "YYYY-MM-DD/YYYY-MM-DD")
    #expect(rig.manager.settingValue("daily-notes", "folder") == "daily")
    // ⇧⌘← stays Text: Select to Line Start; the day steps are on ⌥⌘← and ⌥⌘→.
    #expect(await until { rig.manager.mirror.shortcuts.contains { $0.command == "daily-notes.previous" } })
    #expect(rig.manager.mirror.shortcuts.contains { $0.command == "text.select-line-start" && $0.keys == "cmd-shift-left" })
    #expect(rig.manager.mirror.shortcuts.contains { $0.command == "daily-notes.previous" && $0.keys == "alt-cmd-left" })
    let entry = try #require(rig.manager.entry("daily-notes"))
    #expect(entry.builtin)
    #expect(entry.about == "A note for every day: today’s note from a template, and the one before or after the note you’re on.\nVersion 1.0.0 · built in · can read and change notes")
}

@MainActor @Test func dailyNotesEndToEnd() async throws {
    let rig = try await dailyRig()
    let app = rig.app
    let t = LocalDate.today().description
    let year = String(t.prefix(4))
    let dayNote = rig.url("daily/\(t)/\(t).md")

    // Today's Note: created from the template, then opened.
    #expect(await run(rig, "today") { app.note == dayNote })
    #expect(read(dayNote) == "# \(t)\n\(formatted(t, "EEEE")) \(t) \(year)\n")
    // Again: just opened.
    app.setText("# \(t)\nedited\n")
    app.saveNote()
    #expect(await run(rig, "today") { app.opened.count == 2 })
    #expect(read(dayNote) == "# \(t)\nedited\n")

    // New Block: Untitled.md next to the day note, caret in its body.
    let block0 = rig.url("daily/\(t)/Untitled.md")
    #expect(await run(rig, "new-block") { app.note == block0 })
    #expect(read(block0) == "---\ntags:\n---\n\n")
    #expect((app.anchor, app.head, app.reading) == (15, 15, false))
    let block1 = rig.url("daily/\(t)/Untitled 1.md")
    #expect(await run(rig, "new-block") { app.note == block1 })

    // Resume Last Block: the most recently changed one, on a new line below its text.
    write("---\ntags:\n---\n\nFirst thought", to: block0)
    let base = Date()
    setDates(block0, created: base, modified: base.addingTimeInterval(60))
    // (A creation date later than the modification date is clamped to it.)
    setDates(block1, created: base.addingTimeInterval(1), modified: base.addingTimeInterval(1))
    rig.manager.vaultChanged()
    #expect(await run(rig, "resume-block") { app.note == block0 && app.text.hasSuffix("First thought\n") })
    #expect(app.head == app.text.utf16.count)
    #expect(app.anchor == app.head)
    // …or at its end when its last line is blank.
    app.setText("---\ntags:\n---\n\nFirst thought\n", caret: 0)
    app.saveNote()
    setDates(block0, modified: base.addingTimeInterval(120))
    rig.manager.vaultChanged()
    let opens = app.opened.count
    #expect(await run(rig, "resume-block") { app.opened.count == opens + 1 && app.head == app.text.utf16.count })
    #expect(app.text == "---\ntags:\n---\n\nFirst thought\n")

    // Extract to Block: the selection moves into a new block next to the open note.
    app.openNote(dayNote)
    app.setText("# \(t)\nkeep\nmove me  \nkeep too\n")
    let from = app.offset(ofLine: 2)
    app.select(app.offset(ofLine: 3), from)
    let block2 = rig.url("daily/\(t)/Untitled 2.md")
    #expect(await run(rig, "extract-block") { app.note == block2 })
    #expect(read(block2) == "---\ntags:\n---\n\nmove me\n")
    #expect(app.head == app.text.utf16.count)
    #expect(read(dayNote) == "# \(t)\nkeep\nkeep too\n")
    setDates(block2, created: base.addingTimeInterval(2))
    rig.manager.vaultChanged()

    // Previous / Next Block: by creation time; from the day note, the first or last.
    app.openNote(dayNote)
    #expect(await run(rig, "next-block") { app.note == block0 })
    #expect(await run(rig, "next-block") { app.note == block1 })
    #expect(await run(rig, "next-block") { app.note == block2 })
    #expect(await run(rig, "next-block") { app.notices.last == "This is the day’s last block" })
    #expect(await run(rig, "previous-block") { app.note == block1 })
    #expect(await run(rig, "previous-block") { app.note == block0 })
    #expect(await run(rig, "previous-block") { app.notices.last == "This is the day’s first block" })
    app.openNote(dayNote)
    #expect(await run(rig, "previous-block") { app.note == block2 })

    // Schedule Today / Push One Day: ⏳ on the caret's line.
    write("- [ ] Buy milk 📅 2026-12-01 ^abc\nplain line\n  * [/] going ⏳ 2026-01-31\n\n", to: rig.url("Tasks.md"))
    app.openNote(rig.url("Tasks.md"))
    #expect(await run(rig, "schedule-today") { app.text.hasPrefix("- [ ] Buy milk ⏳ \(t) 📅 2026-12-01 ^abc\n") })
    #expect(app.head == "- [ ] Buy milk ⏳ \(t) 📅 2026-12-01 ^abc".utf16.count)
    let tomorrow = LocalDate.today().adding(days: 1)!.description
    #expect(await run(rig, "push-day") { app.text.hasPrefix("- [ ] Buy milk ⏳ \(tomorrow) 📅 2026-12-01 ^abc\n") })
    app.select(app.offset(ofLine: 1), app.offset(ofLine: 1) + 3)
    #expect(await run(rig, "schedule-today") { app.text.contains("\n- [ ] plain line ⏳ \(t)\n") })
    #expect(app.caretLine == 1)
    app.select(app.offset(ofLine: 2), app.offset(ofLine: 2))
    #expect(await run(rig, "push-day") { app.text.contains("\n  * [/] going ⏳ 2026-02-01\n") })
    // A blank line stays as it is.
    app.select(app.offset(ofLine: 3), app.offset(ofLine: 3))
    let before = app.version
    #expect(rig.manager.runPluginCommand("daily-notes.schedule-today", source: .hotkey))
    await settle(0.3)
    #expect(app.version == before)
    // Not one of a day's blocks.
    #expect(await run(rig, "next-block") { app.notices.last == "This note isn’t one of a day’s blocks" })

    // Previous / Next Daily Note: the nearest days with notes.
    write("old", to: rig.url("daily/2020-01-01/2020-01-01.md"))
    write("future", to: rig.url("daily/2099-12-31/Some block.md"))
    rig.manager.vaultChanged()
    // From a note that isn't a daily note: around today.
    #expect(await run(rig, "next") { app.note == rig.url("daily/2099-12-31/Some block.md") })
    app.openNote(dayNote)
    #expect(await run(rig, "previous") { app.note == rig.url("daily/2020-01-01/2020-01-01.md") })
    #expect(await run(rig, "previous") { app.notices.last == "No earlier daily note" })
    #expect(await run(rig, "next") { app.note == dayNote })
    // A day without its note opens its latest block.
    #expect(await run(rig, "next") { app.note == rig.url("daily/2099-12-31/Some block.md") })
    #expect(await run(rig, "next") { app.notices.last == "No later daily note" })

    // Daily Note…: newest first, today selected.
    app.pickAnswer = { items in items.firstIndex { $0.title.contains("2020") } }
    #expect(await run(rig, "pick") { app.note == rig.url("daily/2020-01-01/2020-01-01.md") })
    let pick = try #require(app.lastPick)
    #expect(pick.placeholder == "Find a day…")
    #expect(pick.selected == 1)
    #expect(pick.items == [
        PluginPickItem(title: formatted("2099-12-31", "EEEE, d MMMM yyyy"), detail: "1 note"),
        PluginPickItem(title: formatted(t, "EEEE, d MMMM yyyy"), detail: "Today"),
        PluginPickItem(title: formatted("2020-01-01", "EEEE, d MMMM yyyy"), detail: ""),
    ])
    // Dismissed: nothing happens.
    app.pickAnswer = { _ in nil }
    let picks = app.opened.count
    #expect(rig.manager.runPluginCommand("daily-notes.pick", source: .menu))
    await settle(0.3)
    #expect(app.opened.count == picks)

    // Links.
    #expect(rig.manager.openURL("konijn://plugin/daily-notes/today?day=2001-02-03"))
    #expect(await until { app.note == rig.url("daily/2001-02-03/2001-02-03.md") })
    #expect(read(rig.url("daily/2001-02-03/2001-02-03.md")) == "# 2001-02-03\n\(formatted("2001-02-03", "EEEE")) 2001-02-03 \(year)\n")
    #expect(rig.manager.openURL("konijn://plugin/daily-notes/new-block/"))
    #expect(await until { app.note == rig.url("daily/\(t)/Untitled 3.md") })
    // Resume: the block changed last (block0's date is in the future).
    #expect(rig.manager.openURL("konijn://plugin/daily-notes/resume-block"))
    #expect(await until { app.note == block0 })
    // Not a link of a running plugin: dropped, but still handled.
    #expect(rig.manager.openURL("konijn://plugin/nobody/today"))
    #expect(!rig.manager.openURL("konijn://task/abc"))
}

@MainActor @Test func dailyNotesWithOneFilePerDay() async throws {
    let rig = try await dailyRig()
    let app = rig.app
    let t = LocalDate.today().description
    rig.manager.setSetting("daily-notes", "format", "YYYY-MM-DD")
    rig.manager.setSetting("daily-notes", "folder", "/journal/")
    #expect(read(rig.url(".konijn/plugins/daily-notes/settings.json")) == "{\n  \"folder\": \"/journal/\",\n  \"format\": \"YYYY-MM-DD\"\n}")
    #expect(await run(rig, "today") { app.note == rig.url("journal/\(t).md") })
    #expect(await run(rig, "new-block") { app.notices.last?.hasPrefix("Blocks need a folder for each day") == true })
    #expect(app.notices.last == "Blocks need a folder for each day: set the note name to YYYY-MM-DD/YYYY-MM-DD in Settings ▸ Plugins ▸ Daily Notes")
    #expect(await run(rig, "resume-block") { app.notices.count == 2 })
    // No template: an empty note.
    rig.manager.setSetting("daily-notes", "template", "")
    #expect(rig.manager.openURL("konijn://plugin/daily-notes/today?day=2026-01-05"))
    #expect(await until { app.note == rig.url("journal/2026-01-05.md") })
    #expect(read(rig.url("journal/2026-01-05.md")) == "")
    // The settings survive a restart of the vault.
    rig.manager.setVault(rig.root)
    #expect(await until { rig.manager.entry("daily-notes")?.status == .running })
    #expect(rig.manager.settingValue("daily-notes", "format") == "YYYY-MM-DD")
    // Turned off: its commands go, and plugins.json remembers.
    rig.manager.setEnabled("daily-notes", false)
    #expect(rig.manager.entry("daily-notes")?.status == .off)
    #expect(await until { app.commands.isEmpty })
    #expect(read(rig.url(".konijn/plugins.json")) == "{\n  \"daily-notes\": false\n}")
    #expect(!rig.manager.runPluginCommand("daily-notes.today", source: .palette))
    rig.manager.setVault(rig.root)
    #expect(rig.manager.entry("daily-notes")?.enabled == false)
    #expect(rig.manager.entry("daily-notes")?.status == .off)
}
