import Foundation
import KonijnCore
import KonijnMarkdown
import Testing

@testable import KonijnSync

// Ported from src/tasks/engine.rs tests.

@Test func onlyTasksWithADayAreMirrored() throws {
    let env = Env("mirror")
    env.write("Note.md", "- [ ] Someday\n- [ ] Call Bob ⏳ 2026-11-14\n- [x] Old 📅 2025-01-01\n")
    let r = try env.pass()
    #expect(r.created == 1)
    let text = env.read("Note.md")
    let line = lines(text)[1]
    #expect(line.hasPrefix("- [ ] Call Bob ⏳ 2026-11-14 ^"), "\(text)")
    #expect(lines(text).first == "- [ ] Someday")
    let rem = env.fake.find("Call Bob")
    #expect(rem.day == d("2026-11-14"))
    #expect(rem.url == KonijnTasks.url(forBlockID: idOf(line)))
    // Idempotent.
    let again = try env.pass()
    #expect(again.created == 0 && again.updated == 0 && again.noteEdits == 0)
}

@Test func changesFlowBothWays() throws {
    let env = Env("both")
    env.write("Note.md", "- [ ] Call Bob ⏳ 2026-11-14\n")
    try env.pass()
    // Reminders → notes.
    env.fake.edit("Call Bob") { r in
        r.day = d("2026-11-16")
        r.completed = true
        r.completionDay = d("2026-11-13")
    }
    let r = try env.pass()
    #expect(r.noteEdits == 1)
    let text = env.read("Note.md")
    #expect(text.hasPrefix("- [x] Call Bob ⏳ 2026-11-16 ✅ 2026-11-13 ^"), "\(text)")
    #expect(try env.pass().noteEdits == 0)
    // Notes → Reminders.
    let id = idOf(lines(text)[0])
    env.write("Note.md", "- [ ] Call Bob about the car ⏫ ⏳ 2026-11-17 ^\(id)\n")
    let r2 = try env.pass()
    #expect(r2.updated == 1)
    let rem = env.fake.find("Call Bob about the car")
    #expect(rem.day == d("2026-11-17"))
    #expect(!rem.completed)
    #expect(rem.priority == 1)
    let quiet = try env.pass()
    let counts: [Int] = [quiet.created, quiet.updated, quiet.deleted, quiet.noteEdits, quiet.linked]
    #expect(counts == [0, 0, 0, 0, 1])
}

@Test func movingATaskKeepsItsReminder() throws {
    let env = Env("move")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let line = env.read("A.md")
    env.write("A.md", "")
    env.write("Sub/B.md", "# B\n\(line)")
    let r = try env.pass()
    #expect(r.created == 0 && r.deleted == 0)
    #expect(env.store.links.values.first?.path == "Sub/B.md")
    #expect(env.fake.items.count == 1)
}

@Test func deletingATaskDeletesItsReminderAfterGrace() throws {
    let env = Env("delete-md")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n- [ ] Keep 📅 2026-11-30\n")
    try env.pass()
    let text = env.read("A.md")
    env.write("A.md", lines(text)[1])
    #expect(try env.pass().deleted == 0)
    #expect(env.fake.items.count == 2)
    env.later(Reconcile.mdGrace)
    #expect(try env.pass().deleted == 1)
    #expect(env.fake.items.count == 1)
    #expect(env.fake.find("Keep").title == "Keep")
}

@Test func deletingAReminderCancelsTheTask() throws {
    let env = Env("delete-rem")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    try env.fake.delete(env.fake.find("Pay rent").identifier)
    try env.pass()
    #expect(env.read("A.md").hasPrefix("- [ ] Pay rent"))
    env.later(Reconcile.remGrace)
    try env.pass()
    let text = env.read("A.md")
    #expect(text.hasPrefix("- [-] Pay rent 📅 2026-11-30 ❌ 2026-11-13 ^"), "\(text)")
    #expect(env.store.links.isEmpty)
    // Cancelled tasks aren't mirrored again.
    #expect(try env.pass().created == 0)
}

@Test func aDeletedListIsRecreated() throws {
    let env = Env("list")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    env.fake.listIDs = []
    env.fake.items = []
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(env.fake.find("Pay rent").listID != "L1")
    #expect(env.read("A.md").hasPrefix("- [ ] Pay rent"))
}

@Test func aChosenDefaultListTakesTheRemindersAlong() throws {
    let env = Env("default")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n- [ ] Report ⏳ 2026-11-14 ^rep001\n")
    env.fake.listIDs.append("Work")
    env.store.listChoices["rep001"] = "Work"
    try env.pass()
    let first = env.store.list!
    #expect(env.fake.find("Pay rent").listID == first)
    env.fake.listIDs.append("Main")
    env.store.setDefaultList("Main")
    let r = try env.pass()
    #expect(r.updated == 1)
    #expect(env.fake.find("Pay rent").listID == "Main")
    #expect(env.fake.find("Report").listID == "Work")
    #expect(r.defaultList == "Main")
    // New ones go there too.
    env.write("B.md", "- [ ] Call Bob ⏳ 2026-11-14\n")
    #expect(try env.pass().created == 1)
    #expect(env.fake.find("Call Bob").listID == "Main")
    // Deleting the old list makes nothing again.
    env.fake.listIDs.removeAll { $0 == first }
    try env.pass()
    #expect(!env.fake.listIDs.contains(first))
    #expect(env.fake.listIDs.count == 2)
}

@Test func aDeletedDefaultListGivesWayToAnother() throws {
    let env = Env("gone")
    env.fake.listIDs.append("Main")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let first = env.store.list!
    env.fake.listIDs.removeAll { $0 == first }
    env.fake.items = []
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(env.fake.find("Pay rent").listID == "Main")
    #expect(env.fake.listIDs == ["Main"])
}

@Test func copiedLinesGetTheirOwnId() throws {
    let env = Env("dupe")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let line = env.read("A.md")
    env.write("A.md", line + line)
    let r = try env.pass()
    #expect(r.created == 1)
    let ids = Set(lines(env.read("A.md")).map(idOf))
    #expect(ids.count == 2)
    #expect(env.fake.items.count == 2)
}

@Test func aLostStoreAdoptsExistingReminders() throws {
    let env = Env("adopt")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    env.store.links = [:]
    let r = try env.pass()
    #expect(r.created == 0)
    #expect(env.fake.items.count == 1)
    #expect(env.store.links.count == 1)
}

@Test(arguments: ["safire", "larch"])
func aReminderFromBeforeTheRenameIsAdopted(_ scheme: String) throws {
    let env = Env("adopt-legacy-\(scheme)")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let id = try #require(env.store.links.keys.first)
    env.fake.items[0].url = "\(scheme)://task/" + id
    env.fake.items[0].identifier = "renamed"
    env.store.links = [:]
    let r = try env.pass()
    #expect(r.created == 0)
    #expect(env.fake.items.count == 1)
    #expect(env.store.links[id]?.reminder == "renamed")
}

@Test func recurringTaskCompletedInReminders() throws {
    let env = Env("recur")
    env.write("A.md", "- [ ] Water plants 🔁 every week 📅 2026-11-13\n")
    try env.pass()
    env.fake.edit("Water plants") { r in
        r.completed = true
        r.completionDay = d("2026-11-13")
    }
    try env.pass()
    let text = env.read("A.md")
    let l = lines(text)
    #expect(l[0] == "- [ ] Water plants 🔁 every week 📅 2026-11-20", "\(text)")
    #expect(l[1].hasPrefix("- [x] Water plants 🔁 every week 📅 2026-11-13 ✅ 2026-11-13 ^"))
    // The next occurrence becomes a reminder of its own on the next pass.
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(env.fake.items.count == 2)
}

@Test func plannedIntoAChosenListAndMoved() throws {
    let env = Env("lists")
    env.fake.listIDs.append("Work")
    env.write("A.md", "- [ ] Report ⏳ 2026-11-14 ^rep001\n- [ ] Other ⏳ 2026-11-14\n")
    env.store.listChoices["rep001"] = "Work"
    let r = try env.pass()
    #expect(r.created == 2)
    #expect(env.fake.find("Report").listID == "Work")
    #expect(env.fake.find("Other").listID != "Work")
    #expect(env.store.listChoices.isEmpty)
    // Moving a planned task to another list moves its reminder.
    let other = idOf(lines(env.read("A.md"))[1])
    env.store.listChoices[other] = "Work"
    let r2 = try env.pass()
    #expect(r2.updated == 1)
    #expect(env.fake.find("Other").listID == "Work")
    #expect(env.store.links[other]?.list == "Work")
    #expect(env.store.listChoices.isEmpty)
    #expect(try env.pass().updated == 0)
}

@Test func unscheduleAndRescheduleKeepsThePair() throws {
    let env = Env("unplan")
    env.write("A.md", "- [ ] Pay rent ⏳ 2026-11-30\n")
    try env.pass()
    let id = idOf(env.read("A.md"))
    env.write("A.md", "- [ ] Pay rent ^\(id)\n")
    try env.pass()
    #expect(env.fake.find("Pay rent").day == nil)
    env.fake.edit("Pay rent") { $0.day = d("2026-12-01") }
    try env.pass()
    #expect(env.read("A.md") == "- [ ] Pay rent ⏳ 2026-12-01 ^\(id)\n")
    #expect(env.fake.items.count == 1)
}

// Branches without a Rust test.

@Test func anUnreadableVaultFailsThePass() throws {
    let env = Env("no-vault")
    try FileManager.default.removeItem(at: env.root)
    #expect {
        try env.rawPass()
    } throws: { ($0 as? SyncError)?.message.hasPrefix("Can’t read the vault: ") == true }
    #expect(env.fake.calls == 0)
}

@Test func noReminderListFailsThePass() throws {
    let env = Env("no-list")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    env.fake.failing = ["ensureList"]
    #expect(throws: SyncError("ensureList failed")) { try env.rawPass() }
    #expect(env.fake.items.isEmpty)
    // The block id was still given (step 2 comes first), so nothing is lost.
    #expect(env.read("A.md").contains(" ^"))
}

@Test func theLinkedCopyKeepsItsIDWhereverItSorts() throws {
    let env = Env("dupe-linked")
    env.write("B.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let line = env.read("B.md")
    let id = idOf(lines(line)[0])
    // A copy in a note that sorts first: the copy is renumbered, not the original.
    env.write("A.md", line)
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(idOf(lines(env.read("B.md"))[0]) == id)
    #expect(idOf(lines(env.read("A.md"))[0]) != id)
    #expect(env.store.links[id]?.path == "B.md")
}

@Test func anUnreadableNoteKeepsItsReminder() throws {
    let env = Env("lossy")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    // Not UTF-8 any more: can't tell whether the task is still there.
    try Data([0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE9, 0x0A]).write(to: env.url("A.md"))
    try env.pass()
    env.later(Reconcile.mdGrace + 10)
    let r = try env.pass()
    #expect(r.deleted == 0)
    #expect(env.fake.items.count == 1)
    #expect(env.store.links.count == 1)
}

@Test func anICloudPlaceholderKeepsItsReminder() throws {
    let env = Env("icloud")
    env.write("Sub/A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    // Evicted: only `.A.md.icloud` is left.
    try FileManager.default.removeItem(at: env.url("Sub/A.md"))
    env.write("Sub/.A.md.icloud", "")
    try env.pass()
    env.later(Reconcile.mdGrace + 10)
    #expect(try env.pass().deleted == 0)
    #expect(env.store.links.count == 1)
}

@Test func anUnreadableFolderKeepsItsReminders() throws {
    let env = Env("locked")
    env.write("Locked/A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let locked = env.url("Locked").path(percentEncoded: false)
    chmod(locked, 0)
    defer {
        chmod(locked, 0o755)
        _ = env  // keep the folder until it can be removed
    }
    try env.pass()
    env.later(Reconcile.mdGrace + 10)
    #expect(try env.pass().deleted == 0)
    #expect(env.store.links.count == 1)
}

@Test func aDeletedNoteInADeletedFolderIsGone() throws {
    let env = Env("folder-gone")
    env.write("Sub/Deep/A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    try FileManager.default.removeItem(at: env.url("Sub"))
    let r = try env.pass()
    #expect(r.wakeIn == Reconcile.mdGrace)
    env.later(10)
    #expect(try env.pass().wakeIn == Reconcile.mdGrace - 10)
    env.later(Reconcile.mdGrace)
    #expect(try env.pass().deleted == 1)
    #expect(env.fake.items.isEmpty && env.store.links.isEmpty)
}

@Test func aDeletedReminderWakesTheSyncBeforeItsGraceEnds() throws {
    let env = Env("wake")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    env.fake.items = []
    #expect(try env.pass().wakeIn == Reconcile.remGrace)
    env.later(Reconcile.remGrace + 100)
    #expect(try env.pass().wakeIn == nil)
}

@Test func aFailedUpdateKeepsTheOldBase() throws {
    let env = Env("fail-update")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let id = idOf(env.read("A.md"))
    env.write("A.md", "- [ ] Pay the rent 📅 2026-11-30 ^\(id)\n")
    env.fake.failing = ["update"]
    let r = try env.rawPass()
    #expect(r.errors == ["Reminders: update failed"])
    #expect(env.store.links[id]?.title == "Pay rent")
    env.fake.failing = []
    #expect(try env.pass().updated == 1)
    #expect(env.fake.find("Pay the rent").title == "Pay the rent")
    #expect(env.store.links[id]?.title == "Pay the rent")
}

@Test func aFailedFetchLeavesEveryPairAlone() throws {
    let env = Env("fail-get")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let before = env.store
    env.fake.items = []
    env.fake.failing = ["get"]
    env.later(Reconcile.remGrace + 100)
    let r = try env.rawPass()
    #expect(r.errors.allSatisfy { $0 == "Reminders: get failed" } && !r.errors.isEmpty)
    #expect(env.store.links == before.links)
    #expect(env.read("A.md").hasPrefix("- [ ] Pay rent"))
}

@Test func aFailedListCheckIsUnknown() throws {
    let env = Env("fail-exists")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    env.fake.items = []
    env.fake.failing = ["listExists"]
    env.later(Reconcile.remGrace + 100)
    try env.pass()
    #expect(env.store.links.count == 1)
    #expect(env.store.links.values.first?.remMissingSince == nil)
    #expect(env.read("A.md").hasPrefix("- [ ] Pay rent"))
}

@Test func aFailedCreateIsReportedAndRetried() throws {
    let env = Env("fail-create")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    env.fake.failing = ["create"]
    let r = try env.rawPass()
    #expect(r.errors == ["Reminders: create failed"])
    #expect(env.store.links.isEmpty)
    env.fake.failing = []
    #expect(try env.pass().created == 1)
}

@Test func choicesForGoneTasksOrListsAreForgotten() throws {
    let env = Env("choices")
    env.write("A.md", "- [ ] Report ⏳ 2026-11-14 ^rep001\n")
    env.store.listChoices["gone01"] = "L1"
    env.store.listChoices["rep001"] = "Nowhere"
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(env.store.listChoices.isEmpty)
    // Created in the default list, not the unknown one.
    #expect(env.fake.find("Report").listID == env.store.list)
}

@Test func cancelledAndUndatedTasksAreNeverMirrored() throws {
    let env = Env("never")
    env.write("A.md", "- [-] Dropped ⏳ 2026-11-14\n- [ ] Undated ^und001\n> - [ ] Quoted ⏳ 2026-11-15\n")
    let r = try env.pass()
    #expect(r.created == 1)
    #expect(env.fake.items.map(\.title) == ["Quoted"])
    #expect(lines(env.read("A.md"))[0] == "- [-] Dropped ⏳ 2026-11-14")
}

@Test func aPassSavesTheStoreOnlyWhenItChanged() throws {
    let env = Env("save")
    let dir = env.root.appending(path: ".db")
    env.store = SyncStore.load(in: dir, vault: env.root)
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    let file = try #require(env.store.file)
    #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    let saved = try JSONDecoder().decode(SyncStore.self, from: Data(contentsOf: file))
    #expect(saved.links == env.store.links)
    try FileManager.default.removeItem(at: file)
    try env.pass()
    #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
}

@Test func nonASCIITitlesSyncBothWays() throws {
    let env = Env("unicode")
    env.write("Заметка.md", "- [ ] Купить 🥛 молоко ⏳ 2026-11-14\n")
    try env.pass()
    #expect(env.fake.find("Купить 🥛 молоко").day == d("2026-11-14"))
    env.fake.edit("Купить 🥛 молоко") { $0.title = "Купить 🥛 кефир" }
    try env.pass()
    let line = lines(env.read("Заметка.md"))[0]
    #expect(line.hasPrefix("- [ ] Купить 🥛 кефир ⏳ 2026-11-14 ^"), "\(line)")
    #expect(env.store.links.values.first?.path == "Заметка.md")
}

@Test func aReminderMovedInRemindersIsFollowed() throws {
    let env = Env("moved-in-reminders")
    env.fake.listIDs.append("Home")
    env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n")
    try env.pass()
    env.fake.edit("Pay rent") { $0.listID = "Home" }
    #expect(try env.pass().updated == 0)
    #expect(env.store.links.values.first?.list == "Home")
}
