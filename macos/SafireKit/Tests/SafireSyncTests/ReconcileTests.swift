import SafireMarkdown
import Testing

@testable import SafireSync

// Ported from src/tasks/reconcile.rs tests.

private func base() -> SyncLink {
    SyncLink(
        reminder: "R1", external: "E1", list: "L", path: "Note.md", title: "Buy milk", day: d("2026-11-14"),
        done: false, priority: 0)
}

private func md(
    path: String = "Note.md", title: String = "Buy milk", day: LocalDate? = d("2026-11-14"), done: Bool = false,
    priority: Int = 0, modified: Double? = 100
) -> MdSide {
    MdSide(path: path, title: title, day: day, done: done, priority: priority, modified: modified)
}

private func rem() -> ReminderData {
    ReminderData(
        identifier: "R1", externalID: "E1", listID: "L", title: "Buy milk", day: d("2026-11-14"), completed: false,
        priority: 0, modified: 50)
}

private let now: Int64 = 1_000_000
private let today = d("2026-11-13")

private func run(_ m: MdLookup, _ r: RemLookup) -> SyncPlan {
    Reconcile.reconcile(base(), md: m, rem: r, now: now, today: today)
}

@Test func nothingChanged() {
    #expect(run(.found(md()), .found(rem())) == SyncPlan(link: base()))
}

@Test func notesChangesGoToReminders() {
    let plan = run(.found(md(title: "Buy oat milk", day: d("2026-11-15"), done: true, priority: 1)), .found(rem()))
    #expect(plan.md.isEmpty)
    #expect(
        plan.rem == ReminderPatch(title: "Buy oat milk", day: .some(d("2026-11-15")), completed: true, priority: 1))
    let link = plan.link!
    #expect(link.title == "Buy oat milk" && link.day == d("2026-11-15") && link.done && link.priority == 1)
}

@Test func reminderChangesGoToNotes() {
    var r = rem()
    r.title = "Buy kefir"
    r.day = nil
    r.completed = true
    r.completionDay = d("2026-11-12")
    r.priority = 5
    let plan = run(.found(md()), .found(r))
    #expect(plan.rem == nil)
    #expect(plan.md == [.setTitle("Buy kefir"), .setDay(nil), .complete(d("2026-11-12")), .setPriority(.medium)])
    let link = plan.link!
    #expect(link.day == nil && link.done && link.priority == 5)
}

@Test func bothSidesDifferentFieldsMerge() {
    var r = rem()
    r.title = "Buy milk and eggs"
    let plan = run(.found(md(day: d("2026-11-20"))), .found(r))
    #expect(plan.md == [.setTitle("Buy milk and eggs")])
    #expect(plan.rem?.day == .some(d("2026-11-20")))
}

@Test func conflictNewerWins() {
    let m = md(day: d("2026-11-20"), modified: 100)
    var r = rem()
    r.day = d("2026-11-21")
    r.modified = 200
    #expect(run(.found(m), .found(r)).md == [.setDay(d("2026-11-21"))])
    r.modified = 50
    #expect(run(.found(m), .found(r)).rem?.day == .some(d("2026-11-20")))
}

@Test func sameChangeOnBothSidesIsQuiet() {
    var r = rem()
    r.completed = true
    let plan = run(.found(md(done: true)), .found(r))
    #expect(plan.md.isEmpty && plan.rem == nil)
    #expect(plan.link?.done == true)
}

@Test func reopeningInRemindersReopensTheTask() {
    var link = base()
    link.done = true
    let plan = Reconcile.reconcile(link, md: .found(md(done: true)), rem: .found(rem()), now: now, today: today)
    #expect(plan.md == [.reopen])
}

@Test func prioritiesCompareByClass() {
    // 🔺 and ⏫ are both "high" in Reminders: no ping-pong.
    var link = base()
    link.priority = 1
    var r = rem()
    r.priority = 3
    let plan = Reconcile.reconcile(
        link, md: .found(md(priority: Reconcile.priorityClass(.highest))), rem: .found(r), now: now, today: today)
    #expect(plan.md.isEmpty && plan.rem == nil)
}

@Test func deletedTaskDeletesReminderAfterGrace() {
    let first = run(.gone, .found(rem()))
    #expect(!first.deleteReminder)
    let waiting = first.link!
    #expect(waiting.mdMissingSince == now)
    let later = Reconcile.reconcile(waiting, md: .gone, rem: .found(rem()), now: now + Reconcile.mdGrace, today: today)
    #expect(later.deleteReminder)
    #expect(later.link == nil)
    // Back before the grace ran out (cut and paste): nothing happens.
    let back = Reconcile.reconcile(waiting, md: .found(md()), rem: .found(rem()), now: now + 10, today: today)
    #expect(back.link?.mdMissingSince == nil)
}

@Test func deletedReminderCancelsTaskAfterGrace() {
    let first = run(.found(md()), .gone)
    #expect(first.md.isEmpty)
    let waiting = first.link!
    let later = Reconcile.reconcile(waiting, md: .found(md()), rem: .gone, now: now + Reconcile.remGrace, today: today)
    #expect(later.md == [.cancel(today)])
    #expect(later.link == nil)
    // A finished task just loses its link.
    let done = Reconcile.reconcile(
        waiting, md: .found(md(done: true)), rem: .gone, now: now + Reconcile.remGrace, today: today)
    #expect(done.md.isEmpty && done.link == nil)
}

@Test func unknownStatesWait() {
    #expect(run(.unknown, .gone).link == base())
    #expect(run(.found(md()), .unknown).link == base())
    #expect(run(.found(md()), .unknown).md == [])
}

@Test func lostListDropsTheLinkOnly() {
    #expect(run(.found(md()), .listGone) == SyncPlan())
}

@Test func followsMovesAndNewIdentifiers() {
    var r = rem()
    r.identifier = "R2"
    let link = run(.found(md(path: "Other.md")), .found(r)).link!
    #expect(link.path == "Other.md")
    #expect(link.reminder == "R2")
}

// Branches without a Rust test.

@Test func goneOnBothSidesForgetsThePair() {
    #expect(run(.gone, .gone) == SyncPlan())
    #expect(run(.gone, .listGone) == SyncPlan())
}

@Test func aMissingTaskNeverDeletesAReminderItCantSee() {
    let first = run(.gone, .unknown)
    let later = Reconcile.reconcile(first.link!, md: .gone, rem: .unknown, now: now + 1000, today: today)
    #expect(!later.deleteReminder)
    #expect(later.link?.mdMissingSince == now)
}

@Test func aMissingReminderWaitsThenTheTimerResets() {
    let first = run(.found(md()), .gone)
    #expect(first.link?.remMissingSince == now)
    // Not yet.
    let soon = Reconcile.reconcile(first.link!, md: .found(md()), rem: .gone, now: now + 5, today: today)
    #expect(soon.link?.remMissingSince == now && soon.md.isEmpty)
    // Found again: the timer is cleared.
    let back = Reconcile.reconcile(first.link!, md: .found(md()), rem: .found(rem()), now: now + 5, today: today)
    #expect(back.link?.remMissingSince == nil)
}

@Test func unknownModificationTimesFavourTheNotes() {
    var r = rem()
    r.day = d("2026-11-21")
    r.modified = nil
    #expect(run(.found(md(day: d("2026-11-20"))), .found(r)).rem?.day == .some(d("2026-11-20")))
    r.modified = 1e12
    #expect(run(.found(md(day: d("2026-11-20"), modified: nil)), .found(r)).rem?.day == .some(d("2026-11-20")))
}

@Test func completionWithoutADayUsesToday() {
    var r = rem()
    r.completed = true
    #expect(run(.found(md()), .found(r)).md == [.complete(today)])
}

@Test func titlesCompareWithWhitespaceCollapsed() {
    var r = rem()
    r.title = "  Buy \t milk\n"
    let plan = run(.found(md(title: "Buy  milk")), .found(r))
    #expect(plan.md.isEmpty && plan.rem == nil)
    #expect(plan.link?.title == "Buy milk")
}

@Test func theLinkLearnsTheListAndKeepsAKnownExternalID() {
    var r = rem()
    r.externalID = nil
    r.listID = "Other"
    let link = run(.found(md()), .found(r)).link!
    #expect(link.external == "E1")
    #expect(link.list == "Other")
    r.externalID = "E2"
    #expect(run(.found(md()), .found(r)).link?.external == "E2")
}

@Test func priorityClasses() {
    #expect((0...10).map(Reconcile.priorityClass) == [0, 1, 1, 1, 1, 5, 9, 9, 9, 9, 9])
    let task: [Tasks.Priority] = [.highest, .high, .medium, .none, .low, .lowest]
    #expect(task.map(Reconcile.priorityClass) == [1, 1, 5, 0, 9, 9])
    #expect([1, 5, 9, 0].map(Reconcile.mdPriority) == [.high, .medium, .low, .none])
}

@Test func titleNormalization() {
    #expect(Reconcile.normTitle("") == "")
    #expect(Reconcile.normTitle("   ") == "")
    #expect(Reconcile.normTitle(" a  b\u{00A0}c\u{2003}d ") == "a b c d")
}

@Test func newLinksStartFromTheReminder() {
    var r = rem()
    r.title = "Buy  milk "
    r.priority = 7
    r.completed = true
    let link = Reconcile.newLink(path: "Sub/N.md", reminder: r)
    #expect(
        link
            == SyncLink(
                reminder: "R1", external: "E1", list: "L", path: "Sub/N.md", title: "Buy milk",
                day: d("2026-11-14"), done: true, priority: 9))
}
