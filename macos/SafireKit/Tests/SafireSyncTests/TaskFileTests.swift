import Foundation
import SafireCore
import SafireMarkdown
import Testing

@testable import SafireSync

// Ported from src/tasks/edit.rs tests.

private func temp(_ name: String, _ bytes: [UInt8]) -> URL {
    let dir = tempDir("task-edit-\(name)")
    let url = dir.appending(path: "Note.md")
    try! Data(bytes).write(to: url)
    return url
}

private func temp(_ name: String, _ text: String) -> URL {
    temp(name, Array(text.utf8))
}

private func contents(_ url: URL) -> String {
    try! String(contentsOf: url, encoding: .utf8)
}

private func cleanUp(_ url: URL) {
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
}

@Test func editsByIdAndByLine() throws {
    let url = temp("basic", "# T\r\n- [ ] One ^a1\r\n- [ ] Two\r\n")
    defer { cleanUp(url) }
    let reqs = [
        TaskEditRequest(locator: .blockID("a1"), edits: [.setDay(d("2026-11-14"))]),
        TaskEditRequest(locator: .line(5, raw: "- [ ] Two"), edits: [.complete(d("2026-11-13"))]),
        TaskEditRequest(locator: .blockID("missing"), edits: [.reopen]),
    ]
    #expect(try TaskFile.edit(url, reqs) == [true, true, false])
    // Line endings survive.
    #expect(contents(url) == "# T\r\n- [ ] One ⏳ 2026-11-14 ^a1\r\n- [x] Two\r\n")
}

@Test func recurringCompletionInsertsNextAbove() throws {
    let url = temp("recur", "- [ ] Water 🔁 every day ⏳ 2026-11-13 ^w1\n")
    defer { cleanUp(url) }
    try TaskFile.edit(url, [TaskEditRequest(locator: .blockID("w1"), edits: [.complete(d("2026-11-13"))])])
    #expect(
        contents(url)
            == "- [ ] Water 🔁 every day ⏳ 2026-11-14\n- [x] Water 🔁 every day ⏳ 2026-11-13 ✅ 2026-11-13 ^w1\n")
}

@Test func ignoresLookalikesInCode() throws {
    let url = temp("code", "```\n- [ ] X ^c1\n```\n- [ ] X ^c1\n")
    defer { cleanUp(url) }
    try TaskFile.edit(url, [TaskEditRequest(locator: .blockID("c1"), edits: [.cancel(d("2026-11-13"))])])
    #expect(contents(url) == "```\n- [ ] X ^c1\n```\n- [-] X ^c1\n")
}

// Branches without a Rust test.

@Test func aLineLocatorNeedsTheExactLineOrUniqueText() throws {
    let url = temp("line", "- [ ] Same\n- [ ] Same\n- [ ] Other\n")
    defer { cleanUp(url) }
    // Exact line and text.
    #expect(try TaskFile.edit(url, [TaskEditRequest(locator: .line(1, raw: "- [ ] Same"), edits: [.reopen, .cancel(d("2026-11-13"))])]) == [true])
    #expect(contents(url) == "- [ ] Same\n- [-] Same\n- [ ] Other\n")
    // Moved, and the text is unique: found by its text.
    #expect(try TaskFile.edit(url, [TaskEditRequest(locator: .line(0, raw: "- [ ] Other"), edits: [.setPriority(.high)])]) == [true])
    #expect(contents(url) == "- [ ] Same\n- [-] Same\n- [ ] Other ⏫\n")
    // Moved, and the text is ambiguous: not found.
    try Data("- [ ] Dup\n- [ ] Dup\n".utf8).write(to: url)
    #expect(try TaskFile.edit(url, [TaskEditRequest(locator: .line(7, raw: "- [ ] Dup"), edits: [.reopen])]) == [false])
}

@Test func lossyNotesAreNeverWritten() throws {
    let url = temp("lossy", [0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE9, 0x0A])
    defer { cleanUp(url) }
    #expect(throws: TaskEditError.notUTF8) {
        try TaskFile.edit(url, [TaskEditRequest(locator: .line(0, raw: "- [ ] \u{FFFD}"), edits: [.reopen])])
    }
    #expect(try Data(contentsOf: url) == Data([0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE9, 0x0A]))
    #expect(TaskEditError.notUTF8.description == "the note isn’t valid UTF-8")
    #expect(TaskEditError.keepsChanging.description == "the note keeps changing")
}

@Test func completingAClosedTaskIsSkippedAndNothingIsWritten() throws {
    let url = temp("closed", "- [x] Done ⏳ 2026-11-12 ✅ 2026-11-12 ^d1\n")
    defer { cleanUp(url) }
    let stamp = try Stamp.of(url)
    #expect(try TaskFile.edit(url, [TaskEditRequest(locator: .blockID("d1"), edits: [.complete(d("2026-11-13"))])]) == [true])
    #expect(contents(url) == "- [x] Done ⏳ 2026-11-12 ✅ 2026-11-12 ^d1\n")
    // Unchanged text: the file isn't touched.
    #expect(try Stamp.of(url) == stamp)
}

@Test func completingWithDeleteRemovesTheLine() throws {
    let url = temp("delete", "# H\n- [ ] Pill 🔁 every day 🏁 delete 📅 2026-11-13 ^p1\nAfter\n")
    defer { cleanUp(url) }
    let reqs = [TaskEditRequest(locator: .blockID("p1"), edits: [.complete(d("2026-11-13")), .setTitle("ignored")])]
    #expect(try TaskFile.edit(url, reqs) == [true])
    #expect(contents(url) == "# H\n- [ ] Pill 🔁 every day 🏁 delete 📅 2026-11-14\nAfter\n")
}

@Test func severalRequestsMakeOneWriteAndKeepTheBOM() throws {
    let url = temp("bom", [0xEF, 0xBB, 0xBF] + Array("- [ ] A ^a\n- [ ] B ^b\n".utf8))
    defer { cleanUp(url) }
    let reqs = [
        TaskEditRequest(locator: .blockID("a"), edits: [.setTitle("A 2"), .setDay(d("2026-11-20"))]),
        TaskEditRequest(locator: .blockID("b"), edits: [.setBlockID("b2"), .setPriority(.low)]),
    ]
    #expect(try TaskFile.edit(url, reqs) == [true, true])
    #expect(try Data(contentsOf: url) == Data([0xEF, 0xBB, 0xBF] + Array("- [ ] A 2 ⏳ 2026-11-20 ^a\n- [ ] B 🔽 ^b2\n".utf8)))
}

@Test func unplanningRemovesBothDates() throws {
    let url = temp("unplan", "- [ ] Report ⏳ 2026-11-14 📅 2026-11-20 ^r1\n")
    defer { cleanUp(url) }
    try TaskFile.edit(url, [TaskEditRequest(locator: .blockID("r1"), edits: [.setDay(nil)])])
    #expect(contents(url) == "- [ ] Report ^r1\n")
}

@Test func editsNonASCIILines() throws {
    let url = temp("unicode", "- [ ] Ёлка 🎄 и **подарки** ^ny\n")
    defer { cleanUp(url) }
    try TaskFile.edit(url, [TaskEditRequest(locator: .blockID("ny"), edits: [.setTitle("Ёлка 🎄 и подарки купить"), .setDay(d("2026-12-31"))])])
    #expect(contents(url) == "- [ ] Ёлка 🎄 и **подарки** купить ⏳ 2026-12-31 ^ny\n")
}

@Test func aMissingNoteThrows() {
    let url = tempDir("task-edit-missing").appending(path: "Nope.md")
    defer { cleanUp(url) }
    #expect(throws: (any Error).self) { try TaskFile.edit(url, []) }
}

@Test func linesSplitAtNewlinesOnly() {
    #expect(TaskFile.splitLines("a\r\nb\n\nc") == ["a\r", "b", "", "c"])
    #expect(TaskFile.splitLines("") == [""])
    #expect(TaskFile.splitLines("x\n") == ["x", ""])
}

// The planner's edits.

@Test func plannerEdits() throws {
    let url = temp("planner", "- [ ] Report\n- [ ] Call ⏳ 2026-11-14 ^call01\n- [x] Done ✅ 2026-11-12\n")
    defer { cleanUp(url) }
    var index = TaskIndex()
    index.refresh([url])
    let items = index.fileTasks(url)
    // Toggle: open → done today; done → open.
    #expect(TaskEditRequest.toggleDone(items[0], today: d("2026-11-13")) == TaskEditRequest(locator: .line(0, raw: "- [ ] Report"), edits: [.complete(d("2026-11-13"))]))
    #expect(TaskEditRequest.toggleDone(items[2]).edits == [.reopen])
    // Plan for a day.
    let plan = TaskEditRequest.plan(items[0], day: d("2026-11-20"), list: nil, index: index)
    #expect(plan.request?.edits == [.setDay(d("2026-11-20"))] && plan.blockID == nil)
    // The same day: nothing to do.
    let same = TaskEditRequest.plan(items[1], day: d("2026-11-14"), list: nil, index: index)
    #expect(same.request == nil && same.blockID == "call01")
    // Into a list: a block id is added.
    let listed = TaskEditRequest.plan(items[0], day: d("2026-11-20"), list: "Work", index: index)
    let id = try #require(listed.blockID)
    #expect(id != "call01" && id.count == 6)
    #expect(listed.request?.edits == [.setBlockID(id), .setDay(d("2026-11-20"))])
    try TaskFile.edit(url, [listed.request!])
    #expect(lines(contents(url))[0] == "- [ ] Report ⏳ 2026-11-20 ^\(id)")
    // Unplan.
    let unplan = TaskEditRequest.plan(items[1], day: nil, list: nil, index: index)
    try TaskFile.edit(url, [unplan.request!])
    #expect(lines(contents(url))[1] == "- [ ] Call ^call01")
}
