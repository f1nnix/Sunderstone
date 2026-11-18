import Foundation
import Testing
@testable import KonijnCore

@Test func theBarShowsWhatIsThereInItsOrder() {
    let bar = ActionBar(ids: ["daily-notes.new-block", "file.new-note", "list.search", "file.new-note"])
    #expect(bar.ids == ["daily-notes.new-block", "file.new-note", "list.search"])
    let available = ["list.search", "file.new-note", "file.open-note", "file.command-palette"]
    // The plugin's command isn't loaded: kept, not shown.
    #expect(bar.shown(available, id: { $0 }) == ["file.new-note", "list.search"])
    #expect(bar.others(available, id: { $0 }) == ["file.open-note", "file.command-palette"])
}

@Test func addingRemovingAndReorderingKeepHiddenOnesInPlace() {
    var bar = ActionBar(ids: ["list.search", "daily-notes.new-block", "file.new-note"])
    bar.add("file.command-palette")
    bar.add("list.search")
    #expect(bar.ids == ["list.search", "daily-notes.new-block", "file.new-note", "file.command-palette"])
    // Reordered as the edit sheet shows them (without the hidden one).
    bar.reorder(["file.command-palette", "list.search", "file.new-note"])
    #expect(bar.ids == ["file.command-palette", "daily-notes.new-block", "list.search", "file.new-note"])
    bar.reorder(["file.new-note", "nope"])
    #expect(bar.ids == ["file.command-palette", "daily-notes.new-block", "list.search", "file.new-note"])
    bar.remove("list.search")
    #expect(bar.ids == ["file.command-palette", "daily-notes.new-block", "file.new-note"])
}

@Test func theBarIsKeptPerDevice() throws {
    let defaults = try #require(UserDefaults(suiteName: "ActionBarTests.\(UUID())"))
    #expect(ActionBar.load(defaults) == ActionBar())
    var bar = ActionBar.load(defaults)
    bar.remove("list.search")
    bar.save(defaults)
    #expect(ActionBar.load(defaults).ids == ["file.command-palette", "file.new-note"])
    // Back to the defaults: nothing stored, so new defaults reach it.
    ActionBar().save(defaults)
    #expect(defaults.object(forKey: ActionBar.defaultsKey) == nil)
    // Emptied is kept empty.
    ActionBar(ids: []).save(defaults)
    #expect(ActionBar.load(defaults).ids.isEmpty)
}
