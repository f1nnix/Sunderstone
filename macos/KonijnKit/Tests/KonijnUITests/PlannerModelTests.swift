#if os(macOS)
import Foundation
import KonijnMarkdown
import KonijnSync
import Testing

@testable import KonijnUI

// The planner's logic (Sources/KonijnUI/Planner/PlannerModel.swift), ported
// from src/planner.rs (its `day_titles` test) and the behaviour in
// docs/spec-app.md §6.

private func d(_ s: String) -> LocalDate { LocalDate(s)! }

/// Friday.
private let today = d("2026-11-13")

private func url(_ name: String) -> URL { URL(filePath: "/vault/\(name).md") }

/// Tasks of notes given as name → text.
private func tasks(_ notes: [(String, String)]) -> [TaskItem] {
    notes.flatMap { TaskIndex.parseTasks(url: url($0.0), text: $0.1) }
}

private func snapshot(
    _ notes: [(String, String)], anchor: LocalDate = today, query: String = "", checklists: Set<String> = [],
    showChecklists: Bool = false, events: [CalendarEvent] = [], lists: PlannerLists = .none,
    others: [ReminderData] = [], otherLists: [ReminderList] = [], showDone: Bool = true,
    lingering: [PlannerKey: Bool] = [:]
) -> PlannerSnapshot {
    let checklistURLs = Set(checklists.map { url($0).path(percentEncoded: false) })
    return PlannerSnapshot(
        PlannerInput(
            tasks: tasks(notes), isChecklist: { checklistURLs.contains($0.path(percentEncoded: false)) }, today: today,
            anchor: anchor, query: query, showChecklists: showChecklists, events: events, others: others,
            otherLists: otherLists, lists: lists, showDone: showDone, lingering: lingering, calendar: utc))
}

private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

/// The titles of a column's task rows, in order.
private func titles(_ c: PlannerColumnContent) -> [String] {
    c.rows.compactMap { $0.task?.title }
}

/// The rows of a column in short: "# note", "= day", "- task", "@ event".
private func outline(_ c: PlannerColumnContent) -> [String] {
    c.rows.compactMap { row in
        switch row {
        case .noteHeader(let n): "# \(n)"
        case .dayHeader(let t, _, _): "= \(t)"
        case .task(let t): "- \(t.title)"
        case .reminder(let r): "* \(r.title)"
        case .event(let e): "@ \(e.title)"
        case .empty(let s): "(\(s))"
        case .gap: nil
        }
    }
}

private func section(_ s: PlannerSnapshot, _ day: LocalDate) -> [String] {
    guard let sec = s.days.sections.first(where: { $0.day == day }) else { return [] }
    return sec.rows.compactMap { i in
        switch s.days.rows[i] {
        case .task(let t): t.title
        case .reminder(let r): "*" + r.title
        case .event(let e): "@" + e.title
        default: nil
        }
    }
}

// MARK: - Dates (planner.rs:1239-1247)

@Test func dayTitles() {
    #expect(PlannerDates.dayTitle(today, today: today).title == "Today")
    #expect(PlannerDates.dayTitle(today, today: today).subtitle == "Friday, 13 November")
    #expect(PlannerDates.dayTitle(d("2026-11-14"), today: today).title == "Tomorrow")
    #expect(PlannerDates.dayTitle(d("2026-11-14"), today: today).subtitle == "Saturday, 14 November")
    let monday = PlannerDates.dayTitle(d("2026-11-16"), today: today)
    #expect(monday.title == "Monday" && monday.subtitle == "16 November")
    // Further than a week: still the weekday.
    #expect(PlannerDates.dayTitle(d("2026-11-25"), today: today) == ("Wednesday", "25 November"))
    #expect(PlannerMenu.nextWeekday(.saturday, after: today, inclusive: true) == d("2026-11-14"))
    #expect(PlannerMenu.nextWeekday(.monday, after: today, inclusive: false) == d("2026-11-16"))
}

@Test func nextWeekdayEdges() {
    let saturday = d("2026-11-14"), monday = d("2026-11-16")
    // This Weekend includes today; Next Week doesn't.
    #expect(PlannerMenu.nextWeekday(.saturday, after: saturday, inclusive: true) == saturday)
    #expect(PlannerMenu.nextWeekday(.monday, after: monday, inclusive: false) == d("2026-11-23"))
    #expect(PlannerMenu.nextWeekday(.monday, after: d("2026-11-15"), inclusive: false) == monday)
}

@Test func shortDatesAndRange() {
    #expect(PlannerDates.shortDate(d("2026-12-05"), today: today) == "5 Dec")
    #expect(PlannerDates.shortDate(d("2027-01-05"), today: today) == "5 Jan 2027")
    #expect(PlannerDates.shortDate(d("2025-09-30"), today: today) == "30 Sep 2025")
    #expect(PlannerDates.range(anchor: today) == "13 November – 26 November")
    #expect(PlannerDates.range(anchor: d("2026-12-25")) == "25 December – 7 January")
}

@Test func eventTimes() {
    let t = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 9, minute: 5))!
    #expect(PlannerDates.time(t, calendar: utc) == "09:05")
    let u = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 17, minute: 30))!
    #expect(PlannerDates.time(u, calendar: utc) == "17:30")
}

// MARK: - Unplanned

@Test func unplannedGroupsOpenUndatedTasksByNote() {
    let s = snapshot([
        ("beta", "- [ ] B2\n- [ ] B1 ⏳ 2026-11-14\n- [x] B done\n- [-] B cancelled\n- [ ] B3"),
        ("Alpha", "- [/] A in progress\n- [ ] A dated 📅 2026-11-20"),
        ("gamma", "No tasks"),
    ])
    #expect(outline(s.unplanned) == ["# Alpha", "- A in progress", "# beta", "- B2", "- B3"])
    #expect(s.unplannedCount == 3)
    #expect(s.unplanned.keys.map(\.line) == [0, 0, 4])
}

@Test func unplannedEmptyTexts() {
    #expect(outline(snapshot([("a", "- [ ] x ⏳ 2026-11-13")]).unplanned) == ["(Every task has a day.)"])
    let filtered = snapshot([("a", "- [ ] Buy milk")], query: "zzz")
    #expect(outline(filtered.unplanned) == ["(No matching tasks)"])
    #expect(filtered.filtering && filtered.unplannedCount == 0)
}

@Test func unplannedFilterMatchesTitleOrNoteName() {
    let notes = [("Shopping", "- [ ] Milk\n- [ ] Bread"), ("Work", "- [ ] Report\n- [ ] Call Bob")]
    #expect(titles(snapshot(notes, query: "mlk").unplanned) == ["Milk"])
    #expect(titles(snapshot(notes, query: "  WORK ").unplanned) == ["Report", "Call Bob"])
    #expect(titles(snapshot(notes, query: "").unplanned) == ["Milk", "Bread", "Report", "Call Bob"])
}

@Test func checklistNotesAreLeftOutUnlessAskedFor() {
    let notes = [("Packing", "- [ ] Socks\n- [ ] Passport ⏳ 2026-11-14\n- [x] Hat"), ("Work", "- [ ] Report")]
    let s = snapshot(notes, checklists: ["Packing"])
    #expect(titles(s.unplanned) == ["Report"])
    // Open, undated boxes of checklist notes (the dated one still shows on its day).
    #expect(s.checklistCount == 1)
    #expect(section(s, d("2026-11-14")) == ["Passport"])
    let all = snapshot(notes, checklists: ["Packing"], showChecklists: true)
    #expect(titles(all.unplanned) == ["Socks", "Report"])
    // The count doesn't depend on the filter.
    #expect(snapshot(notes, query: "report", checklists: ["Packing"]).checklistCount == 1)
    #expect(snapshot(notes).checklistCount == 0)
}

// MARK: - Days

@Test func fourteenDaySectionsFromTheAnchor() {
    let s = snapshot([])
    let days = s.days.sections.compactMap(\.day)
    #expect(days.count == 14)
    #expect(days.first == today && days.last == d("2026-11-26"))
    #expect(s.days.rows.first == .dayHeader(title: "Today", subtitle: "Friday, 13 November", isToday: true))
    let later = snapshot([], anchor: d("2026-11-20"))
    #expect(later.days.sections.compactMap(\.day).first == d("2026-11-20"))
    #expect(later.days.sections.compactMap(\.day).last == d("2026-12-03"))
}

@Test func dayTasksOpenFirstThenPriorityPathLine() {
    let s = snapshot([
        ("b", "- [x] done high ⏫ ⏳ 2026-11-14\n- [ ] plain ⏳ 2026-11-14\n- [ ] low 🔽 ⏳ 2026-11-14"),
        ("a", "- [ ] a plain ⏳ 2026-11-14\n- [ ] a medium 🔼 ⏳ 2026-11-14\n- [-] a cancelled 📅 2026-11-14"),
    ])
    #expect(section(s, d("2026-11-14")) == ["a medium", "a plain", "plain", "low", "done high", "a cancelled"])
}

@Test func dueDateCountsAsTheDayWhenNotScheduled() {
    let s = snapshot([("n", "- [ ] due only 📅 2026-11-15\n- [ ] both ⏳ 2026-11-14 📅 2026-11-20")])
    #expect(section(s, d("2026-11-15")) == ["due only"])
    #expect(section(s, d("2026-11-14")) == ["both"])
    #expect(section(s, d("2026-11-20")).isEmpty)
}

@Test func overdueSection() {
    let notes = [
        ("n", "- [ ] older ⏳ 2026-11-01\n- [ ] newer ⏳ 2026-11-10\n- [ ] urgent ⏫ ⏳ 2026-11-10\n- [x] done late ⏳ 2026-11-02\n- [ ] today ⏳ 2026-11-13")
    ]
    let s = snapshot(notes)
    let overdue = s.days.sections.first!
    #expect(overdue.day == nil)
    #expect(s.days.rows[overdue.rows.lowerBound] == .dayHeader(title: "Overdue", subtitle: "", isToday: false))
    #expect(outline(s.days).prefix(5) == ["= Overdue", "- older", "- urgent", "- newer", "= Today"])
    // Overdue rows show their day, in red.
    let older = s.days.rows[overdue.rows.lowerBound + 1].task!
    #expect(older.details.first == PlannerDetail(text: "1 Nov", late: true))
    // Keys: Overdue first, then the days.
    #expect(s.days.keys.map(\.line) == [0, 2, 1, 4])
    // Not shown once the anchor is after today.
    let later = snapshot(notes, anchor: d("2026-11-20"))
    #expect(later.days.sections.allSatisfy { $0.day != nil })
    #expect(!titles(later.days).contains("older"))
    // Nothing overdue: no section.
    #expect(snapshot([("n", "- [ ] x ⏳ 2026-11-13")]).days.sections.first?.day == today)
}

@Test func eventsComeBeforeTasksAllDayFirst() {
    func at(_ day: Int, _ hour: Int) -> Date { utc.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour))! }
    let events = [
        CalendarEvent(title: "Lunch", start: at(13, 12), end: at(13, 13), allDay: false),
        CalendarEvent(title: "Standup", start: at(13, 9), end: at(13, 9) + 900, allDay: false),
        CalendarEvent(title: "Holiday", start: at(13, 0), end: at(14, 0), allDay: true),
        CalendarEvent(title: "Trip", start: at(13, 18), end: at(15, 10), allDay: false),
        CalendarEvent(title: "Midnight", start: at(14, 0), end: at(14, 0), allDay: false),
    ]
    let s = snapshot([("n", "- [ ] Task ⏳ 2026-11-13")], events: events)
    #expect(section(s, today) == ["@Holiday", "@Standup", "@Lunch", "@Trip", "Task"])
    // An event belongs to every day it overlaps; a zero-length one at
    // midnight to none (Rust's overlap rule).
    #expect(section(s, d("2026-11-14")) == ["@Trip"])
    #expect(section(s, d("2026-11-15")) == ["@Trip"])
    #expect(section(s, d("2026-11-16")).isEmpty)
}

@Test func sectionsAreAtLeast44PointsTall() {
    let s = snapshot([("n", "- [ ] Task ⏳ 2026-11-14")])
    func height(_ day: LocalDate) -> CGFloat {
        let sec = s.days.sections.first { $0.day == day }!
        return sec.rows.reduce(0) { $0 + s.days.rows[$1].height }
    }
    #expect(height(today) == 44)  // header 28 + gap 16
    #expect(height(d("2026-11-14")) == CGFloat(28 + 28 + 8))
    // Every row of a day belongs to its section (drop targets).
    let sec = s.days.sections.first { $0.day == d("2026-11-14") }!
    for r in sec.rows { #expect(s.days.section(atRow: r)?.day == d("2026-11-14")) }
    #expect(s.days.section(atRow: s.days.rows.count - 1) == nil)  // the bottom space
}

// MARK: - Task rows

@Test func taskRowDetails() {
    let s = snapshot([
        ("Work", "- [ ] Report ⏫ ⏳ 2026-11-14 📅 2026-11-12\n- [ ] Water plants 🔁 every week ⏳ 2026-11-14\n- [ ] ⏳ 2026-11-14 🔽"),
        ("Home", "- [ ] Later 🔼 📅 2026-11-20\n- [ ] Same day 📅 2026-11-21 ⏳ 2026-11-21"),
    ])
    let rows = s.days.rows.compactMap(\.task)
    let report = rows.first { $0.title == "Report" }!
    #expect(report.marks == "!!!")
    #expect(report.details == [PlannerDetail(text: "Due 12 Nov", late: true), PlannerDetail(text: "Work", name: true)])
    let plants = rows.first { $0.title == "Water plants" }!
    #expect(plants.details.map(\.text) == ["↻", "Work"])
    let untitled = rows.first { $0.title == "Untitled task" }!
    #expect(untitled.marks == "!")
    let later = rows.first { $0.title == "Later" }!
    #expect(later.marks == "!!")
    // Due equal to the day: not repeated.
    #expect(rows.first { $0.title == "Same day" }!.details.map(\.text) == ["Home"])
    // Unplanned rows show no note name (the group header does).
    let u = snapshot([("Work", "- [ ] Thing 🔁 every day")]).unplanned.rows.compactMap(\.task)
    #expect(u.first!.details.map(\.text) == ["↻"])
}

@Test func doneTasksAreNotLate() {
    let s = snapshot([("n", "- [x] Shipped ⏳ 2026-11-14 📅 2026-11-01")])
    let row = s.days.rows.compactMap(\.task).first!
    #expect(row.details.first == PlannerDetail(text: "Due 1 Nov", late: false))
    #expect(!row.isOpen && row.status == .done)
}

@Test func accessibilityLabels() {
    let s = snapshot([("Work", "- [x] Report ⏫ ⏳ 2026-11-14 🔁 every day")])
    let row = s.days.rows.compactMap(\.task).first!
    #expect(row.accessibilityLabel == "Report, done, high priority, repeats, Work")
}

// MARK: - Lists

@Test func listBadgesAndMenu() {
    let lists = PlannerLists(
        lists: [ReminderList(id: "L1", title: "Konijn"), ReminderList(id: "L2", title: "Work")], defaultList: "L1",
        taskLists: ["abc123": "L2", "def456": "L1"])
    let s = snapshot(
        [("n", "- [ ] In work ⏳ 2026-11-14 ^abc123\n- [ ] In default ⏳ 2026-11-14 ^def456\n- [ ] No id ⏳ 2026-11-14\n- [ ] Undated ^abc123")],
        lists: lists)
    let rows = (s.days.rows + s.unplanned.rows).compactMap(\.task)
    func row(_ t: String) -> PlannerTaskRow { rows.first { $0.title == t }! }
    #expect(row("In work").badge?.title == "Work")
    #expect(row("In default").badge == nil)
    #expect(row("No id").badge == nil)
    #expect(row("Undated").badge == nil)
    #expect(lists.current(for: row("No id").item) == "L1")
    #expect(lists.current(for: row("Undated").item) == nil)
    #expect(lists.menu(for: row("In work").item).map { "\($0.list.title)\($0.checked ? "✓" : "")" } == ["Konijn", "Work✓"])
    #expect(lists.menu(for: row("Undated").item).isEmpty)
    #expect(lists.initialPickerIndex == 0)
    #expect(PlannerLists(lists: lists.lists, defaultList: "L2").initialPickerIndex == 1)
}

@Test func listsFollowTheSyncSetting() {
    var state = SyncState()
    state.lists = [ReminderList(id: "A", title: "A"), ReminderList(id: "R", title: "Read only", writable: false)]
    state.defaultList = "A"
    state.taskLists = ["x": "A"]
    #expect(PlannerLists(state: state, syncOn: false).isEmpty)
    let on = PlannerLists(state: state, syncOn: true)
    #expect(on.lists.map(\.id) == ["A"])
    #expect(on.defaultList == "A" && on.taskLists == ["x": "A"])
    let debug = PlannerLists.debug("Konijn,Work,Home")
    #expect(debug.lists.map(\.title) == ["Konijn", "Work", "Home"])
    #expect(debug.defaultList == "Konijn")
}

// MARK: - Keyboard

@Test func arrowKeysMoveWithinAColumn() {
    let s = snapshot([("n", "- [ ] U1\n- [ ] U2\n- [ ] D1 ⏳ 2026-11-13\n- [ ] D2 ⏳ 2026-11-15")])
    let k = { (line: Int) in PlannerKey(url: url("n"), line: line) }
    // Nothing selected: ↓ the first, ↑ the last of Days.
    #expect(PlannerKeyboard.move(nil, by: 1, in: s) == PlannerSelection(column: .days, key: k(2)))
    #expect(PlannerKeyboard.move(nil, by: -1, in: s) == PlannerSelection(column: .days, key: k(3)))
    // Clamped at the ends.
    let last = PlannerSelection(column: .days, key: k(3))
    #expect(PlannerKeyboard.move(last, by: 1, in: s) == last)
    #expect(PlannerKeyboard.move(last, by: -1, in: s) == PlannerSelection(column: .days, key: k(2)))
    // Within Unplanned.
    let u1 = PlannerSelection(column: .unplanned, key: k(0))
    #expect(PlannerKeyboard.move(u1, by: 1, in: s) == PlannerSelection(column: .unplanned, key: k(1)))
    #expect(PlannerKeyboard.move(u1, by: -1, in: s) == u1)
    // A selection that is gone counts as none.
    let gone = PlannerSelection(column: .unplanned, key: k(9))
    #expect(PlannerKeyboard.move(gone, by: -1, in: s) == PlannerSelection(column: .unplanned, key: k(1)))
    // ← / →: the column's first task.
    #expect(PlannerKeyboard.switchColumn(to: .unplanned, in: s) == u1)
    #expect(PlannerKeyboard.switchColumn(to: .days, in: s) == PlannerSelection(column: .days, key: k(2)))
}

@Test func arrowKeysDoNothingInAnEmptyColumn() {
    let s = snapshot([("n", "- [ ] Only unplanned")])
    #expect(PlannerKeyboard.move(nil, by: 1, in: s) == nil)
    #expect(PlannerKeyboard.switchColumn(to: .days, in: s) == nil)
    #expect(PlannerKeyboard.switchColumn(to: .unplanned, in: s) != nil)
}

@Test func keysCompareByPath() {
    let a = PlannerKey(url: URL(filePath: "/vault/a/../n.md"), line: 3)
    let b = PlannerKey(url: URL(fileURLWithPath: "/vault/n.md"), line: 3)
    #expect(a == b)
    #expect(Set([a, b]).count == 1)
    #expect(a != PlannerKey(url: URL(filePath: "/vault/n.md"), line: 4))
}

// MARK: - Planning rules

@Test func laterAndEarlier() {
    let r = PlannerRules.self
    #expect(r.shiftedDay(nil, later: true, today: today) == today)
    #expect(r.shiftedDay(nil, later: false, today: today) == nil)
    #expect(r.shiftedDay(d("2026-11-01"), later: true, today: today) == today)
    #expect(r.shiftedDay(today, later: true, today: today) == d("2026-11-14"))
    #expect(r.shiftedDay(d("2026-11-20"), later: true, today: today) == d("2026-11-21"))
    #expect(r.shiftedDay(today, later: false, today: today) == nil)
    #expect(r.shiftedDay(d("2026-11-01"), later: false, today: today) == nil)
    #expect(r.shiftedDay(d("2026-11-14"), later: false, today: today) == today)
}

@Test func anchorRules() {
    let r = PlannerRules.self
    #expect(r.shiftedAnchor(today, by: 7, today: today) == d("2026-11-20"))
    #expect(r.shiftedAnchor(d("2026-11-20"), by: -7, today: today) == today)
    #expect(r.shiftedAnchor(d("2026-11-16"), by: -7, today: today) == today)  // never before today
    #expect(r.shiftedAnchor(d("2026-12-20"), by: 0, today: today) == today)
    // Planning outside the 14 days shown moves them.
    #expect(r.anchor(today, showing: d("2026-11-26"), today: today) == today)
    #expect(r.anchor(today, showing: d("2026-11-27"), today: today) == d("2026-11-27"))
    #expect(r.anchor(d("2026-11-20"), showing: d("2026-11-14"), today: today) == d("2026-11-14"))
    #expect(r.anchor(d("2026-11-20"), showing: d("2026-11-01"), today: today) == today)
    #expect(r.anchor(d("2026-11-20"), showing: nil, today: today) == d("2026-11-20"))
    #expect(r.column(for: nil) == .unplanned && r.column(for: today) == .days)
}

// MARK: - Context menu and picker

@Test func contextMenuDays() {
    #expect(PlannerMenu.quickChoices(today: today).map { "\($0.title) \($0.day)" } == [
        "Today 2026-11-13", "Tomorrow 2026-11-14", "This Weekend 2026-11-14", "Next Week 2026-11-16",
    ])
    #expect(PlannerMenu.nextDays(today: today).map(\.title) == ["Sunday 15", "Monday 16", "Tuesday 17", "Wednesday 18", "Thursday 19"])
    #expect(PlannerMenu.nextDays(today: today).last?.day == d("2026-11-19"))
    #expect(PlannerMenu.pickerHeader(day: d("2026-11-14"), today: today) == "Plan for Tomorrow in")
    #expect(PlannerMenu.pickerHeader(day: d("2026-11-16"), today: today) == "Plan for Monday in")
}

// MARK: - Status line

@Test func statusLine() {
    var s = SyncState()
    #expect(PlannerStatus(state: s, syncOn: false) == .hidden)
    #expect(PlannerStatus(state: s, syncOn: true) == .hidden)
    s.error = "No account can hold reminder lists"
    #expect(PlannerStatus(state: s, syncOn: true).text == "Reminders: No account can hold reminder lists")
    #expect(PlannerStatus(state: s, syncOn: true).button == nil)
    s.access = .full
    #expect(PlannerStatus(state: s, syncOn: true) == .error("No account can hold reminder lists"))
    s.access = .notDetermined
    #expect(PlannerStatus(state: s, syncOn: true).text == "Reminders sync needs access to Reminders.")
    #expect(PlannerStatus(state: s, syncOn: true).button == "Allow…")
    for a in [Access.denied, .restricted, .writeOnly] {
        s.access = a
        #expect(PlannerStatus(state: s, syncOn: true).text == "Konijn can’t access Reminders.")
        #expect(PlannerStatus(state: s, syncOn: true).button == "Open Privacy Settings…")
    }
    #expect(PlannerStatus(state: s, syncOn: false) == .hidden)
}

// MARK: - Order

@Test func pathOrderIsByComponent() {
    #expect(PlannerOrder.pathPrecedes("/v/a/x.md", "/v/a b/x.md"))
    #expect(!PlannerOrder.pathPrecedes("/v/a b/x.md", "/v/a/x.md"))
    #expect(PlannerOrder.pathPrecedes("/v/B.md", "/v/a.md"))  // bytewise
    #expect(PlannerOrder.pathPrecedes("/v/a", "/v/a/b"))
}

@Test func headerNumbers() {
    let s = snapshot([("n", "- [ ] a\n- [ ] b")])
    #expect(!s.canGoBack)
    #expect(snapshot([], anchor: d("2026-11-20")).canGoBack)
    #expect(s.range == "13 November – 26 November")
    #expect(s.unplannedCount == 2)
}

// MARK: - Other reminders (Settings ▸ Tasks ▸ Other reminders)

private func rem(_ id: String, _ title: String, _ day: String?, time: (Int, Int)? = nil, done: Bool = false,
                 list: String = "L", priority: Int = 0) -> ReminderData {
    ReminderData(identifier: id, listID: list, title: title, day: day.map(d), time: time.map { TimeOfDay(hour: $0.0, minute: $0.1) },
                 completed: done, priority: priority)
}

@Test func otherRemindersComeFirstInTheirDayAfterEvents() {
    let notes = [("n", "- [ ] note task ⏳ 2026-11-13")]
    let others = [
        rem("b", "Dentist", "2026-11-13", time: (9, 30)),
        rem("a", "Call mum", "2026-11-13"),
        rem("c", "Bought it", "2026-11-13", done: true),
        rem("t", "Tomorrow's", "2026-11-14"),
    ]
    let start = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 9))!
    let event = CalendarEvent(title: "Standup", start: start, end: start.addingTimeInterval(1800), allDay: false)
    let s = snapshot(notes, events: [event], others: others, otherLists: [ReminderList(id: "L", title: "Home")])
    #expect(section(s, today) == ["@Standup", "*Call mum", "*Dentist", "*Bought it", "note task"])
    #expect(section(s, d("2026-11-14")) == ["*Tomorrow's"])
    // The arrow keys go through them in that order.
    let todayKeys = s.days.keys.prefix(4).map { $0.reminder ?? "task" }
    #expect(todayKeys == ["a", "b", "c", "task"])
    // A row shows its time; its list is the badge.
    let dentist = s.days.rows.compactMap(\.reminder).first { $0.reminder.identifier == "b" }!
    #expect(dentist.details == [PlannerDetail(text: "09:30")])
    #expect(dentist.list?.title == "Home")
    #expect(dentist.accessibilityLabel == "Dentist, from Reminders, list Home, 09:30")
    #expect(s.days.row(of: PlannerKey(reminder: "b")) != nil)
}

@Test func overdueOtherRemindersLeadTheOverdueSection() {
    let notes = [("n", "- [ ] late task ⏳ 2026-11-10")]
    let others = [rem("o", "Late reminder", "2026-11-11"), rem("x", "Done late", "2026-11-11", done: true)]
    let s = snapshot(notes, others: others)
    #expect(outline(s.days).prefix(4) == ["= Overdue", "* Late reminder", "- late task", "= Today"])
    let row = s.days.rows.compactMap(\.reminder).first!
    #expect(row.details.first == PlannerDetail(text: "11 Nov", late: true))
    // Only overdue reminders alone still make the section.
    #expect(snapshot([], others: [rem("o", "Late", "2026-11-11")]).days.sections.first?.day == nil)
    // Not shown once the anchor is after today.
    #expect(!outline(snapshot(notes, anchor: d("2026-11-20"), others: others).days).contains("* Late reminder"))
}

@Test func reminderPriorityMarksAndTitles() {
    #expect(PlannerText.marks(reminderPriority: 1) == "!!!")
    #expect(PlannerText.marks(reminderPriority: 5) == "!!")
    #expect(PlannerText.marks(reminderPriority: 9) == "!")
    #expect(PlannerText.marks(reminderPriority: 0) == "")
    let r = PlannerSnapshot.reminderRow(rem("e", "  ", "2026-11-13", priority: 1), list: nil, showDay: false, today: today)
    #expect(r.title == "New Reminder" && r.marks == "!!!")
}

@Test func reminderKeysAreNotTaskKeys() {
    let task = PlannerKey(url: URL(filePath: "/vault/n.md"), line: -1)
    #expect(PlannerKey(reminder: "a") != task)
    #expect(PlannerKey(reminder: "a") == PlannerKey(reminder: "a"))
    #expect(PlannerKey(reminder: "a") != PlannerKey(reminder: "b"))
}

// MARK: - Completed tasks (Settings ▸ Tasks ▸ Completed tasks) and lingering

/// The key of the task titled `title` in `notes`.
private func key(_ notes: [(String, String)], _ title: String) -> PlannerKey {
    PlannerKey(tasks(notes).first { $0.title == title }!)
}

private let doneNotes = [
    ("n", "- [ ] A ⏳ 2026-11-13\n- [x] B ⏳ 2026-11-13 ✅ 2026-11-13\n- [ ] C ⏳ 2026-11-13\n- [-] D ⏳ 2026-11-14\n- [ ] E ⏳ 2026-11-14"),
]

@Test func completedTasksCanBeHidden() {
    let others = [rem("o", "Open", "2026-11-13"), rem("x", "Closed", "2026-11-13", done: true)]
    #expect(section(snapshot(doneNotes, others: others), today) == ["*Open", "*Closed", "A", "C", "B"])
    let hidden = snapshot(doneNotes, others: others, showDone: false)
    #expect(section(hidden, today) == ["*Open", "A", "C"])
    // Cancelled ones too; the day stays (a drop target).
    #expect(section(hidden, d("2026-11-14")) == ["E"])
    #expect(hidden.days.sections.count == PlannerLayout.dayCount)
    #expect(!hidden.days.keys.contains(key(doneNotes, "B")))
}

@Test func justCheckedOffTasksStayInPlaceForAMoment() {
    // A was checked off here: it stays first, even with done ones hidden.
    let notes = [("n", "- [x] A ⏳ 2026-11-13 ✅ 2026-11-13\n- [ ] C ⏳ 2026-11-13\n- [x] B ⏳ 2026-11-13 ✅ 2026-11-13")]
    let a = key(notes, "A")
    #expect(section(snapshot(notes, showDone: false, lingering: [a: true]), today) == ["A", "C"])
    #expect(section(snapshot(notes, lingering: [a: true]), today) == ["A", "C", "B"])
    // Then it goes below the open ones (or away).
    #expect(section(snapshot(notes), today) == ["C", "A", "B"])
    #expect(section(snapshot(notes, showDone: false), today) == ["C"])
    // Reopened here: it stays among the done ones for a moment.
    let open = [("n", "- [x] B ⏳ 2026-11-13 ✅ 2026-11-13\n- [ ] A ⏳ 2026-11-13\n- [x] C ⏳ 2026-11-13 ✅ 2026-11-13")]
    #expect(section(snapshot(open, lingering: [key(open, "A"): false]), today) == ["B", "A", "C"])
    #expect(section(snapshot(open), today) == ["A", "B", "C"])
}

@Test func justCheckedOffStaysInUnplannedAndOverdue() {
    let notes = [("n", "- [x] Undated ✅ 2026-11-13\n- [ ] Other\n- [x] Late ⏳ 2026-11-10 ✅ 2026-11-13")]
    let s = snapshot(notes, lingering: [key(notes, "Undated"): true, key(notes, "Late"): true])
    #expect(titles(s.unplanned) == ["Undated", "Other"])
    #expect(s.unplannedCount == 1)
    #expect(outline(s.days).prefix(3) == ["= Overdue", "- Late", "= Today"])
    let after = snapshot(notes)
    #expect(titles(after.unplanned) == ["Other"])
    #expect(outline(after.days).first == "= Today")
}

@Test func justCheckedOffRemindersKeepTheirPlace() {
    let others = [rem("a", "Alpha", "2026-11-13", done: true), rem("b", "Beta", "2026-11-13"), rem("l", "Late", "2026-11-11", done: true)]
    let s = snapshot([], others: others, showDone: false, lingering: [PlannerKey(reminder: "a"): true, PlannerKey(reminder: "l"): true])
    #expect(outline(s.days).prefix(5) == ["= Overdue", "* Late", "= Today", "* Alpha", "* Beta"])
    #expect(section(snapshot([], others: others), today) == ["*Beta", "*Alpha"])
}

/// Apply `changes` to `old` the way NSTableView does: what comes out is `new`.
private func applied(_ changes: PlannerRowChanges, _ old: [PlannerRow], _ new: [PlannerRow]) -> [PlannerRow] {
    var rows = old
    for i in changes.removed.reversed() { rows.remove(at: i) }
    for i in changes.inserted { rows.insert(new[i], at: i) }
    for i in changes.changed { rows[i] = new[i] }
    return rows
}

@Test func rowChangesFadeOutOnlyWhatLeft() {
    let notes = [("n", "- [x] A ⏳ 2026-11-13 ✅ 2026-11-13\n- [ ] C ⏳ 2026-11-13\n- [x] Z ⏳ 2026-11-14 ✅ 2026-11-13")]
    let before = snapshot(notes, showDone: false, lingering: [key(notes, "A"): true]).days.rows
    let after = snapshot(notes, showDone: false).days.rows
    let changes = PlannerRowChanges(from: before, to: after)
    #expect(changes.removed == IndexSet(integer: before.firstIndex { $0.task?.title == "A" }!))
    #expect(changes.inserted.isEmpty)
    #expect(applied(changes, before, after) == after)
    #expect(changes.resized.isEmpty)
    // Tomorrow's only task leaves: the section keeps its height, its gap grows.
    let alone = PlannerRowChanges(
        from: snapshot(notes, showDone: false, lingering: [key(notes, "Z"): true]).days.rows, to: after)
    #expect(alone.removed.count == 1 && alone.resized.count == 1 && alone.changed == alone.resized)
    #expect(PlannerRowChanges(from: after, to: after).isEmpty)

    // With done ones shown, A moves below C.
    let shownBefore = snapshot(notes, lingering: [key(notes, "A"): true]).days.rows
    let shownAfter = snapshot(notes).days.rows
    let moved = PlannerRowChanges(from: shownBefore, to: shownAfter)
    #expect(moved.removed.count == 1 && moved.inserted.count == 1)
    #expect(applied(moved, shownBefore, shownAfter) == shownAfter)

    // The last overdue task leaves: the whole section goes.
    let late = [("n", "- [x] Late ⏳ 2026-11-10 ✅ 2026-11-13\n- [ ] C ⏳ 2026-11-13")]
    let lb = snapshot(late, lingering: [key(late, "Late"): true]).days.rows
    let la = snapshot(late).days.rows
    let gone = PlannerRowChanges(from: lb, to: la)
    #expect(gone.removed == IndexSet(0..<3))
    #expect(applied(gone, lb, la) == la)
}

@Test func selectionMovesToTheTaskThatTookItsPlace() {
    let notes = [("n", "- [x] A ⏳ 2026-11-13 ✅ 2026-11-13\n- [ ] B ⏳ 2026-11-13\n- [x] C ⏳ 2026-11-13 ✅ 2026-11-13")]
    let a = key(notes, "A"), b = key(notes, "B"), c = key(notes, "C")
    let old = snapshot(notes, showDone: false, lingering: [a: true, c: false])
    let new = snapshot(notes, showDone: false)
    #expect(PlannerKeyboard.neighbor(of: PlannerSelection(column: .days, key: a), from: old, in: new)?.key == b)
    // The last one: the one above.
    #expect(PlannerKeyboard.neighbor(of: PlannerSelection(column: .days, key: c), from: old, in: new)?.key == b)
    // Still there: unchanged.
    #expect(PlannerKeyboard.neighbor(of: PlannerSelection(column: .days, key: b), from: old, in: new)?.key == b)
    // Nothing left.
    #expect(PlannerKeyboard.neighbor(of: PlannerSelection(column: .days, key: b), from: new, in: snapshot([])) == nil)
}
#endif
