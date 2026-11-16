import SafireMarkdown
import Testing

// Ported from crates/markdown/src/tasks.rs.

private func d(_ s: String) -> LocalDate { LocalDate(s)! }

@Test func parsesFieldsFromTheEnd() {
    let line = "- [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa"
    let t = Tasks.parseTask(line)!
    #expect(t.status == " ")
    #expect(slice(line, t.description) == "Call the bank #finance")
    #expect(t.priority == .high)
    #expect(t.recurrence == "every month")
    #expect(t.scheduled == d("2026-11-14"))
    #expect(t.due == d("2026-11-20"))
    #expect(t.blockId == "k3x9qa")
    #expect(t.day == d("2026-11-14"))
}

@Test func fieldsInTheMiddleAreText() {
    let line = "- [ ] Move 📅 2026-11-14 to Friday"
    let t = Tasks.parseTask(line)!
    #expect(t.due == nil)
    #expect(slice(line, t.description) == "Move 📅 2026-11-14 to Friday")
}

@Test func variants() {
    for line in [
        "* [x] Done ✅ 2026-01-02", "1. [x] Done ✅2026-01-02", "> - [x] Done ✅ 2026-01-02",
        "\t- [x] Done ✅\u{FE0F} 2026-01-02",
    ] {
        let t = Tasks.parseTask(line)
        #expect(t?.done == d("2026-01-02"), "\(line)")
        #expect(t?.isOpen == false)
    }
    #expect(Tasks.parseTask("- [ ]") != nil)
    #expect(Tasks.parseTask("- [x]text") == nil)
    #expect(Tasks.parseTask("- text") == nil)
    #expect(Tasks.parseTask("[ ] text") == nil)
    var t = Tasks.parseTask("- [ ] Plan 📆 2026-03-01")!
    #expect(t.due == d("2026-03-01"))
    t = Tasks.parseTask("- [-] Dropped ❌ 2026-03-01")!
    #expect(t.statusKind == .cancelled)
    t = Tasks.parseTask("- [/] Doing")!
    #expect(t.isOpen)
}

@Test func interleavedTagsAndLeadingTags() {
    var line = "- [ ] Call #mom ⏳ 2026-11-14 #home 🔼"
    var t = Tasks.parseTask(line)!
    #expect(slice(line, t.description) == "Call #mom")
    #expect(t.priority == .medium)
    line = "- [ ] Only #tags #here"
    t = Tasks.parseTask(line)!
    #expect(slice(line, t.description) == "Only #tags #here")
}

@Test func setDatesInPlaceAndInOrder() {
    var t = Tasks.TaskLine("- [ ] Pay rent ^abc")!
    t.setDate(.due, d("2026-12-01"))
    #expect(t.text == "- [ ] Pay rent 📅 2026-12-01 ^abc")
    t.setDate(.scheduled, d("2026-11-28"))
    #expect(t.text == "- [ ] Pay rent ⏳ 2026-11-28 📅 2026-12-01 ^abc")
    t.setPriority(.high)
    #expect(t.text == "- [ ] Pay rent ⏫ ⏳ 2026-11-28 📅 2026-12-01 ^abc")
    t.setDate(.scheduled, d("2026-11-29"))
    #expect(t.text == "- [ ] Pay rent ⏫ ⏳ 2026-11-29 📅 2026-12-01 ^abc")
    t.setDate(.scheduled, nil)
    #expect(t.text == "- [ ] Pay rent ⏫ 📅 2026-12-01 ^abc")
    t.setPriority(.none)
    t.setDate(.due, nil)
    #expect(t.text == "- [ ] Pay rent ^abc")
    t = Tasks.TaskLine("- [ ] Pay rent")!
    t.setDate(.done, d("2026-12-01"))
    #expect(t.text == "- [ ] Pay rent ✅ 2026-12-01")
}

@Test func keepsTheOriginalEmojiVariant() {
    var t = Tasks.TaskLine("- [ ] X 📆 2026-01-01")!
    t.setDate(.due, d("2026-01-05"))
    #expect(t.text == "- [ ] X 📆 2026-01-05")
}

@Test func setDayChangesThePlannedDate() {
    var t = Tasks.TaskLine("- [ ] A")!
    t.setDay(d("2026-11-14"))
    #expect(t.text == "- [ ] A ⏳ 2026-11-14")
    t = Tasks.TaskLine("- [ ] A 📅 2026-11-14")!
    t.setDay(d("2026-11-15"))
    #expect(t.text == "- [ ] A 📅 2026-11-15")
    t = Tasks.TaskLine("- [ ] A ⏳ 2026-11-10 📅 2026-11-14")!
    t.setDay(d("2026-11-12"))
    #expect(t.text == "- [ ] A ⏳ 2026-11-12 📅 2026-11-14")
    t.setDay(nil)
    #expect(t.text == "- [ ] A")
}

@Test func blockIds() {
    var t = Tasks.TaskLine("- [ ] A ⏳ 2026-11-14")!
    t.setBlockId("q1w2e3")
    #expect(t.text == "- [ ] A ⏳ 2026-11-14 ^q1w2e3")
    #expect(t.task.blockId == "q1w2e3")
    t.setBlockId(nil)
    #expect(t.text == "- [ ] A ⏳ 2026-11-14")
    t = Tasks.TaskLine("- [ ] ")!
    t.setBlockId("x")
    #expect(t.text == "- [ ] ^x")
}

@Test func descriptionEditsKeepFields() {
    var t = Tasks.TaskLine("- [ ] Old **title** ⏳ 2026-11-14 ^id")!
    t.setDescription("New title")
    #expect(t.text == "- [ ] New title ⏳ 2026-11-14 ^id")
    // A title that looks like a field doesn't become one.
    t.setDescription("Trip 📅 2026-01-01")
    #expect(t.task.day == d("2026-11-14"))
    #expect(t.task.due == nil)
    t = Tasks.TaskLine("- [ ] Old")!
    t.setDescription("Line one\nline two")
    #expect(t.text == "- [ ] Line one line two")
}

@Test func titlesFromRemindersKeepMarkdownAndTags() {
    var t = Tasks.TaskLine("- [ ] Call [[Bob Smith|Bob]] #family ⏳ 2026-11-14 ^id")!
    t.setTitle("Call Bob #family tomorrow")
    #expect(t.text == "- [ ] Call [[Bob Smith|Bob]] #family tomorrow ⏳ 2026-11-14 ^id")
    t.setTitle("Today: Call Bob #family tomorrow")
    #expect(t.description == "Today: Call [[Bob Smith|Bob]] #family tomorrow")
    // Reminders dropped the tag (it turns typed hashtags into tags): kept.
    t.setTitle("Ring Bob")
    #expect(t.description == "Ring Bob #family")
    // Unchanged plain title: the Markdown stays as it is.
    t = Tasks.TaskLine("- [ ] **Pay** rent")!
    t.setTitle("Pay rent")
    #expect(t.text == "- [ ] **Pay** rent")
}

@Test func doneAndUndone() {
    var t = Tasks.TaskLine("- [ ] A ⏳ 2026-11-14 ^id")!
    t.setDone(true, on: d("2026-11-13"))
    #expect(t.text == "- [x] A ⏳ 2026-11-14 ✅ 2026-11-13 ^id")
    t.setDone(false, on: d("2026-11-13"))
    #expect(t.text == "- [ ] A ⏳ 2026-11-14 ^id")
    // Plain checkboxes get no date.
    t = Tasks.TaskLine("- [ ] Milk")!
    t.setDone(true, on: d("2026-11-13"))
    #expect(t.text == "- [x] Milk")
    t = Tasks.TaskLine("- [ ] A 📅 2026-11-14")!
    t.cancel(on: d("2026-11-13"))
    #expect(t.text == "- [-] A 📅 2026-11-14 ❌ 2026-11-13")
}

@Test func plainTitles() {
    #expect(
        Tasks.plainText("Call [[Bob Smith|Bob]] about **the** [invoice](https://x.y) %%secret%% #work")
            == "Call Bob about the invoice #work")
    #expect(Tasks.plainText("Read [[Note]] and `code`  ==") == "Read Note and code ==")
    #expect(Tasks.plainText("# not a heading") == "# not a heading")
    #expect(Tasks.plainText("") == "")
}

@Test func recurrenceRules() {
    func next(_ rule: String, _ from: String) -> LocalDate? { Tasks.Recurrence(rule)?.next(after: d(from)) }
    #expect(next("every day", "2026-11-13") == d("2026-11-14"))
    #expect(next("every 3 days", "2026-11-13") == d("2026-11-16"))
    #expect(next("every other week", "2026-11-13") == d("2026-11-27"))
    #expect(next("every month", "2026-01-31") == d("2026-02-28"))
    #expect(next("every year", "2028-02-29") == d("2029-02-28"))
    #expect(next("every weekday", "2026-11-13") == d("2026-11-16"))  // Fri → Mon
    #expect(next("every monday, thursday", "2026-11-16") == d("2026-11-19"))
    #expect(next("every week on Sunday", "2026-11-13") == d("2026-11-15"))
    #expect(next("every month on the 15th", "2026-11-13") == d("2026-11-15"))
    #expect(next("every month on the 31st", "2026-11-30") == d("2026-12-31"))
    #expect(next("every fortnight-ish", "2026-11-13") == nil)
    #expect(Tasks.Recurrence("every week when done")!.whenDone)
}

@Test func completingARecurringTask() {
    var t = Tasks.TaskLine("- [ ] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ^abc")!
    var c = t.complete(on: d("2026-11-13"))
    #expect(c.line == "- [x] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ✅ 2026-11-13 ^abc")
    #expect(c.next == "- [ ] Water plants 🔁 every week ⏳ 2026-11-19 📅 2026-11-20")
    t = Tasks.TaskLine("- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-10-01")!
    c = t.complete(on: d("2026-11-13"))
    #expect(c.next == "- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-12-11")
    t = Tasks.TaskLine("- [ ] Once 📅 2026-10-01")!
    #expect(t.complete(on: d("2026-11-13")).next == nil)
}

// ----- added: UTF-16 offsets and the remaining fields ------------------------

@Test func taskRangesAreUTF16() {
    // 📅 and ⏫ are a surrogate pair / one unit; Cyrillic is one unit each.
    let line = "- [ ] Позвонить маме #дом ⏫ 📅 2026-11-20 ^id-1"
    let t = Tasks.parseTask(line)!
    #expect(slice(line, t.description) == "Позвонить маме #дом")
    #expect(t.description == 6..<25)
    let due = t.span(.due)!
    #expect(slice(line, due.range) == "📅 2026-11-20")
    #expect(due.range == 28..<41)  // "📅" is two units
    #expect(slice(line, due.value) == "2026-11-20")
    let pr = t.span(.priority)!
    #expect(slice(line, pr.range) == "⏫")
    #expect(pr.range == 26..<27)
    #expect(pr.value == 27..<27)
    #expect(slice(line, t.blockRange!) == "^id-1")
    #expect(t.statusRange == 3..<4)
    // A status that is a surrogate pair.
    let wide = "- [🙂] x"
    let w = Tasks.parseTask(wide)!
    #expect(w.status == "🙂")
    #expect(w.statusRange == 3..<5)
    #expect(slice(wide, w.description) == "x")
}

@Test func otherFields() {
    let line = "- [ ] Ship it 🆔 abc123 ⛔ dep1, dep2 🏁 Delete ➕ 2026-11-01 🛫 2026-11-02"
    let t = Tasks.parseTask(line)!
    #expect(slice(line, t.description) == "Ship it")
    #expect(t.id == "abc123")
    #expect(t.dependsOn == ["dep1", "dep2"])
    #expect(t.onCompletion == "delete")
    #expect(t.created == d("2026-11-01"))
    #expect(t.start == d("2026-11-02"))
    #expect(t.fields.map(\.field) == [.id, .dependsOn, .onCompletion, .created, .start])
    #expect(t.hasTasksFields)
    #expect(!Tasks.parseTask("- [ ] x 🆔 a1")!.hasTasksFields)
    // An invalid date is still a field, without a value.
    let bad = Tasks.parseTask("- [ ] x 📅 2026-13-40")!
    #expect(bad.span(.due) != nil && bad.due == nil)
}

@Test func deleteOnCompletion() {
    let t = Tasks.TaskLine("- [ ] Daily 🔁 every day 🏁 delete 📅 2026-11-13")!
    let c = t.complete(on: d("2026-11-13"))
    #expect(c.line == nil)
    #expect(c.next == "- [ ] Daily 🔁 every day 🏁 delete 📅 2026-11-14")
}

@Test func titleOnABareBox() {
    // Rust panics here (the edited line would read `- [x]New`); Swift adds
    // the missing space.
    var t = Tasks.TaskLine("- [x]")!
    t.setTitle("New title")
    #expect(t.text == "- [x] New title")
    t = Tasks.TaskLine("1. [ ]")!
    t.setDescription("Text")
    #expect(t.text == "1. [ ] Text")
    // An edit that would break the task prefix is ignored.
    t.setStatus("]")
    #expect(t.text == "1. [ ] Text")
}

@Test func tagsHelper() {
    #expect(Tasks.tags("#a #b x#c #d#e (#f) #тег") == ["#a", "#b", "#d", "#тег"])
    #expect(Tasks.tags("") == [])
}

@Test func localDates() {
    #expect(LocalDate("2026-11-14")?.description == "2026-11-14")
    #expect(LocalDate("2026-2-3") == LocalDate(year: 2026, month: 2, day: 3))
    #expect(LocalDate("2026-02-30") == nil)
    #expect(LocalDate("2026-11-14x") == nil)
    #expect(LocalDate("12026-11-14") == nil)
    #expect(LocalDate("+12026-11-14")?.description == "+12026-11-14")
    #expect(LocalDate(year: 2026, month: 11, day: 16)?.weekday == .monday)
    #expect(LocalDate(year: 1970, month: 1, day: 1)?.weekday == .thursday)
    #expect(d("2026-01-31").adding(months: 1) == d("2026-02-28"))
    #expect(d("2026-12-31").adding(days: 1) == d("2027-01-01"))
    #expect(d("2026-03-01").days(since: d("2026-02-01")) == 28)
}
