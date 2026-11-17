import Foundation
import SafireCore
import SafireMarkdown
import Synchronization
import Testing

@testable import SafireSync

// Reminders that weren't made from notes (the planner's "Other reminders").

private let fast = SyncEngine.Timing(settle: 0.05, wake: 30)

private func day(_ s: String) -> LocalDate { LocalDate(s)! }

private func engine(_ fake: Fake, disabled: Bool = false) -> SyncEngine {
    SyncEngine(backend: fake, storeDirectory: nil, disabled: disabled, timing: fast) { _ in }
}

@Test func remindersFromNotesAreTheLinkedOnesAndTheOnesLinkingBack() {
    let ours = ReminderData(identifier: "a", listID: "L", title: "x", url: "safire://task/k3x9qa")
    let paired = ReminderData(identifier: "b", listID: "L", title: "y")
    let theirs = ReminderData(identifier: "c", listID: "L", title: "z", url: "https://example.com")
    #expect(OtherReminders.isFromNote(ours, linked: []))
    #expect(OtherReminders.isFromNote(paired, linked: ["b"]))
    #expect(!OtherReminders.isFromNote(theirs, linked: ["b"]))
    #expect(!OtherReminders.isFromNote(paired, linked: []))
}

@Test func otherRemindersSortByDayOpenFirstUntimedFirstThenTime() {
    let d1 = day("2026-11-17"), d2 = day("2026-11-18")
    let list = [
        ReminderData(identifier: "late", listID: "L", title: "Late", day: d2),
        ReminderData(identifier: "done", listID: "L", title: "Done", day: d1, completed: true),
        ReminderData(identifier: "nine", listID: "L", title: "Nine", day: d1, time: TimeOfDay(hour: 9, minute: 0)),
        ReminderData(identifier: "eight", listID: "L", title: "Eight", day: d1, time: TimeOfDay(hour: 8, minute: 30)),
        ReminderData(identifier: "b", listID: "L", title: "b untimed", day: d1),
        ReminderData(identifier: "a", listID: "L", title: "A untimed", day: d1),
    ]
    #expect(OtherReminders.sorted(list).map(\.identifier) == ["a", "b", "eight", "nine", "done", "late"])
}

@Test func theEngineLeavesOutRemindersOfNotes() async {
    let fake = Fake()
    fake.listIDs = ["L1"]
    fake.items = [
        ReminderData(identifier: "mine", listID: "L1", title: "From a note", day: day("2026-11-17"), url: "safire://task/abc123"),
        ReminderData(identifier: "dentist", listID: "L1", title: "Dentist", day: day("2026-11-17")),
        ReminderData(identifier: "old", listID: "L1", title: "Overdue", day: day("2026-11-10")),
        ReminderData(identifier: "far", listID: "L1", title: "Later", day: day("2026-12-31")),
        ReminderData(identifier: "undated", listID: "L1", title: "Someday"),
    ]
    let e = engine(fake)
    defer { e.stop() }
    let other = await e.otherReminders(from: day("2026-11-17"), to: day("2026-11-30"), askAccess: false)
    #expect(other?.reminders.map(\.identifier) == ["old", "dentist"])
    #expect(other?.lists.map(\.id) == ["L1"])
}

@Test func withoutAccessThereAreNoOtherReminders() async {
    let fake = Fake()
    fake.access = .notDetermined
    fake.accessAfterRequest = .denied
    let e = engine(fake)
    defer { e.stop() }
    #expect(await e.otherReminders(from: day("2026-11-17"), to: day("2026-11-30"), askAccess: false) == nil)
    #expect(fake.accessRequests == 0)
    #expect(await e.otherReminders(from: day("2026-11-17"), to: day("2026-11-30"), askAccess: true) == nil)
    #expect(fake.accessRequests == 1)
}

@Test func otherRemindersChangeButRemindersOfNotesDont() async {
    let fake = Fake()
    fake.listIDs = ["L1"]
    fake.items = [
        ReminderData(identifier: "mine", listID: "L1", title: "From a note", day: day("2026-11-17"), url: "safire://task/abc123"),
        ReminderData(identifier: "dentist", listID: "L1", title: "Dentist", day: day("2026-11-17")),
    ]
    let e = engine(fake)
    defer { e.stop() }
    let moved = await e.updateOtherReminder("dentist", ReminderPatch(day: .some(day("2026-11-19"))))
    #expect((try? moved.get())?.day == day("2026-11-19"))
    let done = await e.updateOtherReminder("dentist", ReminderPatch(completed: true))
    #expect((try? done.get())?.completed == true)
    let refused = await e.updateOtherReminder("mine", ReminderPatch(completed: true))
    #expect((try? refused.get()) == nil)
    #expect(fake.items.first { $0.identifier == "mine" }?.completed == false)
}

@Test func aDisabledEngineShowsAndChangesNoOtherReminders() async {
    let fake = Fake()
    fake.items = [ReminderData(identifier: "dentist", listID: "L1", title: "Dentist", day: day("2026-11-17"))]
    let e = engine(fake, disabled: true)
    defer { e.stop() }
    #expect(await e.otherReminders(from: day("2026-11-17"), to: day("2026-11-30"), askAccess: true) == nil)
    let r = await e.updateOtherReminder("dentist", ReminderPatch(completed: true))
    #expect((try? r.get()) == nil)
    #expect(fake.calls == 0)
}
