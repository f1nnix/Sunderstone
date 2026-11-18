#if os(macOS)
// The planner's logic without views (docs/spec-app.md §6, Rust src/planner.rs):
// what the two columns show and in what order, how the keyboard moves the
// selection, the context menu's day choices, the status line, and the date
// labels. Everything here is a value computed from the task index, so it is
// tested without a window (Tests/KonijnUITests/PlannerModelTests.swift).

import Foundation
import KonijnCore
import KonijnMarkdown
import KonijnSync

// MARK: - Keys and selection

/// A task, found again by its note and line after the index refreshes
/// (Rust `TaskKey`). Two keys are equal when they name the same file path
/// and line, however the URLs are spelled.
struct PlannerKey: Hashable, Sendable, CustomStringConvertible {
    let url: URL
    let line: Int
    /// The file path (`URL.path`), what equality compares.
    let path: String
    /// A reminder that wasn't made from a note (its identifier); then
    /// `url` and `line` mean nothing.
    let reminder: String?

    init(url: URL, line: Int) {
        self.url = url
        self.line = line
        path = url.standardizedFileURL.path(percentEncoded: false)
        reminder = nil
    }

    init(_ item: TaskItem) {
        self.init(url: item.url, line: item.line)
    }

    init(reminder id: String) {
        url = URL(filePath: "/")
        line = -1
        path = ""
        reminder = id
    }

    static func == (a: PlannerKey, b: PlannerKey) -> Bool { a.reminder == b.reminder && a.line == b.line && a.path == b.path }
    func hash(into h: inout Hasher) {
        h.combine(reminder)
        h.combine(path)
        h.combine(line)
    }

    var description: String { reminder.map { "reminder:\($0)" } ?? "\(path):\(line)" }
}

enum PlannerColumn: Hashable, Sendable {
    case unplanned, days
}

/// The selected task and the column it was selected in.
struct PlannerSelection: Hashable, Sendable {
    var column: PlannerColumn
    var key: PlannerKey
}

// MARK: - Reminders lists

/// The Reminders lists the planner offers (Rust `Planner::lists`): empty
/// when the sync is off; otherwise the writable lists, the default list and
/// each linked task's list.
struct PlannerLists: Equatable, Sendable {
    var lists: [ReminderList] = []
    var defaultList: String?
    /// Block id → list id.
    var taskLists: [String: String] = [:]

    static let none = PlannerLists()

    init(lists: [ReminderList] = [], defaultList: String? = nil, taskLists: [String: String] = [:]) {
        self.lists = lists
        self.defaultList = defaultList
        self.taskLists = taskLists
    }

    init(state: SyncState, syncOn: Bool) {
        guard syncOn else { return }
        lists = state.writableLists
        defaultList = state.defaultList
        taskLists = state.taskLists
    }

    /// Stand-in lists for test runs (`KONIJN_DEBUG_LISTS=Konijn,Work,Home`,
    /// debug builds only), the first one the default.
    static func debug(_ spec: String) -> PlannerLists {
        let colors = [RGBColor(red: 0, green: 0.48, blue: 1), RGBColor(red: 1, green: 0.58, blue: 0), RGBColor(red: 0.2, green: 0.78, blue: 0.35)]
        let lists = spec.split(separator: ",").map(String.init).filter { !$0.isEmpty }.enumerated().map { i, t in
            ReminderList(id: t, title: t, source: "", writable: true, color: colors[i % colors.count])
        }
        return PlannerLists(lists: lists, defaultList: lists.first?.id)
    }

    var isEmpty: Bool { lists.isEmpty }

    /// The list a planned task's reminder is in (or goes to); `nil` for
    /// tasks without a day.
    func current(for item: TaskItem) -> String? {
        guard item.day != nil else { return nil }
        return item.blockID.flatMap { taskLists[$0] } ?? defaultList
    }

    /// The task's list when it isn't the default one (shown as a badge).
    func badge(for item: TaskItem) -> ReminderList? {
        guard let id = current(for: item), id != defaultList else { return nil }
        return lists.first { $0.id == id }
    }

    /// The List ▸ submenu of a planned task: every list, the current one
    /// checked. Empty for unplanned tasks.
    func menu(for item: TaskItem) -> [(list: ReminderList, checked: Bool)] {
        guard item.day != nil else { return [] }
        let current = current(for: item)
        return lists.map { ($0, $0.id == current) }
    }

    /// Where the list picker starts: the default list.
    var initialPickerIndex: Int {
        defaultList.flatMap { d in lists.firstIndex { $0.id == d } } ?? 0
    }
}

// MARK: - Rows

/// A detail at the right of a task row.
struct PlannerDetail: Hashable, Sendable {
    var text: String
    /// Shown in red (overdue), unless on a focused selection.
    var late = false
    /// A name (the task's note): what gives way first when the row is narrow.
    var name = false
}

/// One task in a column.
struct PlannerTaskRow: Hashable, Sendable {
    var item: TaskItem
    var column: PlannerColumn
    /// The title, or "Untitled task".
    var title: String
    /// `!!!`, `!!`, `!` or empty.
    var marks: String
    var details: [PlannerDetail]
    /// The task's Reminders list when it isn't the default one.
    var badge: ReminderList?

    var key: PlannerKey { PlannerKey(item) }
    var status: Tasks.Status { item.task.statusKind }
    var isOpen: Bool { item.isOpen }

    /// What VoiceOver reads for the row.
    var accessibilityLabel: String {
        var parts = [title]
        switch status {
        case .done: parts.append("done")
        case .cancelled: parts.append("cancelled")
        default: break
        }
        switch item.task.priority {
        case .highest, .high: parts.append("high priority")
        case .medium: parts.append("medium priority")
        case .low, .lowest: parts.append("low priority")
        case .none: break
        }
        if let badge { parts.append("list \(badge.title)") }
        for d in details {
            if d.text == "↻" {
                parts.append("repeats")
            } else {
                parts.append(d.late ? "\(d.text), overdue" : d.text)
            }
        }
        return parts.joined(separator: ", ")
    }
}

/// A reminder that wasn't made from a note (Settings ▸ Tasks ▸ Other
/// reminders): shown at the top of its day, with its list instead of a note.
struct PlannerReminderRow: Hashable, Sendable {
    var reminder: ReminderData
    /// Its list (name and colour), if it is known.
    var list: ReminderList?
    var title: String
    /// `!!!`, `!!`, `!` or empty, from the reminder's priority.
    var marks: String
    var details: [PlannerDetail]

    var key: PlannerKey { PlannerKey(reminder: reminder.identifier) }
    var isOpen: Bool { !reminder.completed }

    var accessibilityLabel: String {
        var parts = [title]
        if reminder.completed { parts.append("done") }
        if !marks.isEmpty { parts.append(marks == "!!!" ? "high priority" : marks == "!!" ? "medium priority" : "low priority") }
        parts.append("from Reminders")
        if let list { parts.append("list \(list.title)") }
        for d in details { parts.append(d.late ? "\(d.text), overdue" : d.text) }
        return parts.joined(separator: ", ")
    }
}

/// A row of a column's table.
enum PlannerRow: Hashable, Sendable {
    /// A day ("Today", "Tomorrow", a weekday) or "Overdue".
    case dayHeader(title: String, subtitle: String, isToday: Bool)
    /// A note's name above its unplanned tasks.
    case noteHeader(String)
    case task(PlannerTaskRow)
    case reminder(PlannerReminderRow)
    case event(CalendarEvent)
    /// Empty space (a section's bottom padding).
    case gap(CGFloat)
    /// "Every task has a day." / "No matching tasks".
    case empty(String)

    var height: CGFloat {
        switch self {
        case .dayHeader: PlannerLayout.rowHeight
        case .noteHeader: PlannerLayout.noteHeaderHeight
        case .task, .reminder: PlannerLayout.rowHeight
        case .event: PlannerLayout.eventHeight
        case .gap(let h): h
        case .empty: PlannerLayout.emptyHeight
        }
    }

    /// What stays the same when the row's content changes: a row with the
    /// same identity in the next list is the same row (animated changes).
    enum Identity: Hashable {
        case key(PlannerKey)
        case dayHeader(String, String)
        case noteHeader(String)
        case event(CalendarEvent)
        case gap
        case empty(String)
    }

    var identity: Identity {
        switch self {
        case .task(let t): .key(t.key)
        case .reminder(let r): .key(r.key)
        case .dayHeader(let title, let subtitle, _): .dayHeader(title, subtitle)
        case .noteHeader(let name): .noteHeader(name)
        case .event(let e): .event(e)
        case .gap: .gap
        case .empty(let text): .empty(text)
        }
    }

    var task: PlannerTaskRow? {
        if case .task(let t) = self { return t }
        return nil
    }

    var reminder: PlannerReminderRow? {
        if case .reminder(let r) = self { return r }
        return nil
    }

    /// What selecting the row selects: a task or a reminder.
    var key: PlannerKey? {
        switch self {
        case .task(let t): t.key
        case .reminder(let r): r.key
        default: nil
        }
    }
}

/// Sizes in points (planner.rs:72-74 and the render code).
enum PlannerLayout {
    /// Days shown at once.
    static let dayCount = 14
    static let unplannedWidth: CGFloat = 300
    static let rowHeight: CGFloat = 28
    static let eventHeight: CGFloat = 22
    static let noteHeaderHeight: CGFloat = 26
    static let emptyHeight: CGFloat = 30
    /// A day section is at least this tall (a comfortable drop target).
    static let sectionMinHeight: CGFloat = 44
    /// Space below each section.
    static let sectionGap: CGFloat = 8
    /// Space after the last row of a column.
    static let bottomGap: CGFloat = 40
    /// How long a task just checked off stays where it was before it goes
    /// (fades out, or moves below the open ones), like in Reminders.
    static let linger: Duration = .seconds(1)
}

/// A run of rows in the Days column: "Overdue" (no day, not a drop
/// target) or one day.
struct PlannerSection: Hashable, Sendable {
    var day: LocalDate?
    var rows: Range<Int>
}

/// What one column shows.
struct PlannerColumnContent: Equatable, Sendable {
    var rows: [PlannerRow] = []
    /// Days column only.
    var sections: [PlannerSection] = []
    /// The tasks in the order the column shows them (for the arrow keys).
    var keys: [PlannerKey] = []

    /// The table row of a task or reminder.
    func row(of key: PlannerKey) -> Int? {
        rows.firstIndex { $0.key == key }
    }

    func key(atRow row: Int) -> PlannerKey? {
        rows.indices.contains(row) ? rows[row].key : nil
    }

    func reminder(atRow row: Int) -> PlannerReminderRow? {
        rows.indices.contains(row) ? rows[row].reminder : nil
    }

    func section(atRow row: Int) -> PlannerSection? {
        sections.first { $0.rows.contains(row) }
    }

    func task(atRow row: Int) -> PlannerTaskRow? {
        rows.indices.contains(row) ? rows[row].task : nil
    }
}

// MARK: - Building the columns

/// How a list's rows changed, for NSTableView's animated updates: remove
/// `removed` (old indexes), insert `inserted` (new indexes), then reload
/// `changed` and re-measure `resized` (new indexes, rows that stayed).
struct PlannerRowChanges: Equatable {
    var removed = IndexSet()
    var inserted = IndexSet()
    var changed = IndexSet()
    var resized = IndexSet()

    init(from old: [PlannerRow], to new: [PlannerRow]) {
        for change in new.difference(from: old, by: { $0.identity == $1.identity }) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var i = 0, j = 0
        while i < old.count && j < new.count {
            if removed.contains(i) {
                i += 1
            } else if inserted.contains(j) {
                j += 1
            } else {
                if old[i] != new[j] {
                    changed.insert(j)
                    if old[i].height != new[j].height { resized.insert(j) }
                }
                i += 1
                j += 1
            }
        }
    }

    var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && changed.isEmpty }
}

/// What the planner shows is computed from this.
struct PlannerInput {
    /// Every task of the vault (`TaskIndex.tasks`).
    var tasks: [TaskItem]
    /// The note is `checklist: true`.
    var isChecklist: (URL) -> Bool = { _ in false }
    var today: LocalDate
    /// The first day on the right.
    var anchor: LocalDate
    /// The Unplanned filter as typed.
    var query = ""
    /// Also list the boxes of checklist notes as unplanned.
    var showChecklists = false
    var events: [CalendarEvent] = []
    /// Reminders that weren't made from notes, and every list (for their
    /// names and colours); empty unless Settings ▸ Tasks ▸ Other reminders.
    var others: [ReminderData] = []
    var otherLists: [ReminderList] = []
    var lists = PlannerLists.none
    /// Show done tasks and reminders in their day (Settings ▸ Tasks ▸
    /// Completed tasks); open ones are always shown.
    var showDone = true
    /// Tasks and reminders just checked off (or reopened) in the planner:
    /// for a moment they stay where they were, shown even if done ones are
    /// hidden, then they go to their place (`true`: placed as open).
    var lingering: [PlannerKey: Bool] = [:]
    /// For the days' bounds and event times.
    var calendar = KonijnTasks.calendar
}

/// Both columns and the header's numbers.
struct PlannerSnapshot: Equatable, Sendable {
    var today: LocalDate
    var anchor: LocalDate
    var unplanned = PlannerColumnContent()
    var days = PlannerColumnContent()
    /// Tasks in the Unplanned column (after the filter).
    var unplannedCount = 0
    /// Open undated boxes in checklist notes (the toggle's count).
    var checklistCount = 0
    /// Whether the filter is in use (for the empty text).
    var filtering = false

    func content(_ column: PlannerColumn) -> PlannerColumnContent {
        column == .unplanned ? unplanned : days
    }

    /// "16 November – 29 November".
    var range: String { PlannerDates.range(anchor: anchor) }
    /// "‹" works only after today.
    var canGoBack: Bool { anchor > today }

    init(today: LocalDate, anchor: LocalDate) {
        self.today = today
        self.anchor = anchor
    }

    init(_ input: PlannerInput) {
        today = input.today
        anchor = input.anchor
        let today = input.today

        // Unplanned (planner.rs:263-284): open tasks without a day, by note.
        let query = input.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        filtering = !query.isEmpty
        var groups: [[UInt8]: (url: URL, name: String, tasks: [TaskItem])] = [:]
        let lingering = input.lingering
        /// Open, or just checked off here.
        func listed(_ t: TaskItem) -> Bool { t.isOpen || lingering[PlannerKey(t)] != nil }
        /// Where it goes: with the open ones, or below them.
        func placedOpen(_ t: TaskItem) -> Bool { lingering[PlannerKey(t)] ?? t.isOpen }
        for t in input.tasks where t.day == nil && listed(t) {
            let checklist = input.isChecklist(t.url)
            if checklist { checklistCount += 1 }
            if checklist && !input.showChecklists { continue }
            let note = PlannerText.noteName(t.url)
            if !query.isEmpty && fuzzyScore(query, t.title) == nil && fuzzyScore(query, note) == nil { continue }
            let sortKey = Array((note.lowercased() + t.url.path(percentEncoded: false)).utf8)
            groups[sortKey, default: (t.url, note, [])].tasks.append(t)
        }
        for key in groups.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let g = groups[key]!
            unplanned.rows.append(.noteHeader(g.name))
            for t in g.tasks.sorted(by: { $0.line < $1.line }) {
                let row = PlannerSnapshot.taskRow(t, column: .unplanned, showDay: false, today: today, lists: input.lists)
                unplanned.rows.append(.task(row))
                unplanned.keys.append(row.key)
                if t.isOpen { unplannedCount += 1 }
            }
        }
        if unplanned.rows.isEmpty {
            unplanned.rows.append(.empty(filtering ? "No matching tasks" : "Every task has a day."))
        }
        unplanned.rows.append(.gap(PlannerLayout.bottomGap))

        // Days (planner.rs:883-949).
        let shown = PlannerSnapshot.days(from: input.anchor)
        let last = shown.last ?? input.anchor
        var byDay: [LocalDate: [TaskItem]] = [:]
        var overdue: [TaskItem] = []
        for t in input.tasks {
            guard let d = t.day else { continue }
            if d >= input.anchor && d <= last && (input.showDone || listed(t)) { byDay[d, default: []].append(t) }
            if listed(t) && d < today { overdue.append(t) }
        }
        // Other reminders go first in their day (and in Overdue); one just
        // checked off keeps its place among the open ones for a moment.
        var othersByDay: [LocalDate: [ReminderData]] = [:]
        var othersOverdue: [ReminderData] = []
        let original = Dictionary(input.others.map { ($0.identifier, $0) }, uniquingKeysWith: { a, _ in a })
        let placed = input.others.map { r in
            var r = r
            if let open = lingering[PlannerKey(reminder: r.identifier)] { r.completed = !open }
            return r
        }
        for p in OtherReminders.sorted(placed) {
            guard let r = original[p.identifier], let d = r.day else { continue }
            let listed = !r.completed || lingering[PlannerKey(reminder: r.identifier)] != nil
            if d >= input.anchor && d <= last && (input.showDone || listed) { othersByDay[d, default: []].append(r) }
            if listed && d < today { othersOverdue.append(r) }
        }
        let listsByID = Dictionary(input.otherLists.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func appendOther(_ r: ReminderData, showDay: Bool) {
            let row = PlannerSnapshot.reminderRow(r, list: listsByID[r.listID], showDay: showDay, today: today)
            days.rows.append(.reminder(row))
            days.keys.append(row.key)
        }
        if input.anchor <= today && (!overdue.isEmpty || !othersOverdue.isEmpty) {
            overdue.sort { a, b in a.day != b.day ? a.day! < b.day! : PlannerOrder.precedes(a, b) }
            let start = days.rows.count
            days.rows.append(.dayHeader(title: "Overdue", subtitle: "", isToday: false))
            for r in othersOverdue { appendOther(r, showDay: true) }
            for t in overdue {
                let row = PlannerSnapshot.taskRow(t, column: .days, showDay: true, today: today, lists: input.lists)
                days.rows.append(.task(row))
                days.keys.append(row.key)
            }
            days.rows.append(.gap(PlannerLayout.sectionGap))
            days.sections.append(PlannerSection(day: nil, rows: start..<days.rows.count))
        }
        for day in shown {
            let start = days.rows.count
            let (title, subtitle) = PlannerDates.dayTitle(day, today: today)
            days.rows.append(.dayHeader(title: title, subtitle: subtitle, isToday: day == today))
            var content: CGFloat = 0
            for e in PlannerDates.events(input.events, on: day, calendar: input.calendar) {
                days.rows.append(.event(e))
                content += PlannerLayout.eventHeight
            }
            for r in othersByDay[day] ?? [] {
                appendOther(r, showDay: false)
                content += PlannerLayout.rowHeight
            }
            let tasks = (byDay[day] ?? []).sorted { a, b in
                let oa = placedOpen(a), ob = placedOpen(b)
                return oa != ob ? oa : PlannerOrder.precedes(a, b)
            }
            for t in tasks {
                let row = PlannerSnapshot.taskRow(t, column: .days, showDay: false, today: today, lists: input.lists)
                days.rows.append(.task(row))
                days.keys.append(row.key)
                content += PlannerLayout.rowHeight
            }
            let gap = max(PlannerLayout.sectionGap, PlannerLayout.sectionMinHeight - PlannerLayout.rowHeight - content)
            days.rows.append(.gap(gap))
            days.sections.append(PlannerSection(day: day, rows: start..<days.rows.count))
        }
        days.rows.append(.gap(PlannerLayout.bottomGap))
    }

    /// The days on the right.
    static func days(from anchor: LocalDate) -> [LocalDate] {
        (0..<PlannerLayout.dayCount).compactMap { anchor.adding(days: $0) }
    }

    /// One task row (planner.rs:677-845).
    static func taskRow(_ t: TaskItem, column: PlannerColumn, showDay: Bool, today: LocalDate, lists: PlannerLists) -> PlannerTaskRow {
        let open = t.isOpen
        var details: [PlannerDetail] = []
        if showDay, let d = t.day {
            details.append(PlannerDetail(text: PlannerDates.shortDate(d, today: today), late: d < today && open))
        }
        if let due = t.task.due, let day = t.day, due != day {
            details.append(PlannerDetail(text: "Due " + PlannerDates.shortDate(due, today: today), late: due < today && open))
        }
        if t.task.recurrence != nil {
            details.append(PlannerDetail(text: "↻"))
        }
        if column == .days {
            details.append(PlannerDetail(text: PlannerText.noteName(t.url), name: true))
        }
        return PlannerTaskRow(
            item: t, column: column, title: t.title.isEmpty ? "Untitled task" : t.title,
            marks: PlannerText.marks(t.task.priority), details: details, badge: lists.badge(for: t))
    }

    /// A reminder that wasn't made from a note: its day when overdue, its
    /// time; its list is shown where a task shows its note.
    static func reminderRow(_ r: ReminderData, list: ReminderList?, showDay: Bool, today: LocalDate) -> PlannerReminderRow {
        var details: [PlannerDetail] = []
        if showDay, let d = r.day {
            details.append(PlannerDetail(text: PlannerDates.shortDate(d, today: today), late: d < today && !r.completed))
        }
        if let t = r.time {
            details.append(PlannerDetail(text: PlannerDates.time(t)))
        }
        let title = r.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return PlannerReminderRow(
            reminder: r, list: list, title: title.isEmpty ? "New Reminder" : title,
            marks: PlannerText.marks(reminderPriority: r.priority), details: details)
    }
}

/// Task order within a list: higher priority first, then by note path and
/// line (Rust `order`).
enum PlannerOrder {
    static func precedes(_ a: TaskItem, _ b: TaskItem) -> Bool {
        if a.task.priority != b.task.priority { return a.task.priority > b.task.priority }
        let pa = a.url.path(percentEncoded: false), pb = b.url.path(percentEncoded: false)
        if pa != pb { return pathPrecedes(pa, pb) }
        return a.line < b.line
    }

    /// `PathBuf` order: component by component, bytewise.
    static func pathPrecedes(_ a: String, _ b: String) -> Bool {
        let slash = UInt8(ascii: "/")
        let ca = a.utf8.split(separator: slash)
        let cb = b.utf8.split(separator: slash)
        for (x, y) in zip(ca, cb) where !x.elementsEqual(y) {
            return x.lexicographicallyPrecedes(y)
        }
        return ca.count < cb.count
    }
}

enum PlannerText {
    /// The note's file name without `.md` (Rust `file_stem`).
    static func noteName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    /// Priority marks before the title.
    static func marks(_ p: Tasks.Priority) -> String {
        switch p {
        case .highest, .high: "!!!"
        case .medium: "!!"
        case .low, .lowest: "!"
        case .none: ""
        }
    }

    /// Reminders' own marks for its priority: 1–4 high, 5 medium, 6–9 low.
    static func marks(reminderPriority p: Int) -> String {
        switch p {
        case 1...4: "!!!"
        case 5: "!!"
        case 6...9: "!"
        default: ""
        }
    }
}

// MARK: - Keyboard

/// How the arrow keys move the selection (planner.rs:581-618).
enum PlannerKeyboard {
    /// ↑ (`delta` −1) / ↓ (+1) within the selection's column (Days when
    /// nothing is selected); clamped at the ends. With nothing (findable)
    /// selected, ↓ picks the first task and ↑ the last. `nil`: the column
    /// is empty, nothing changes.
    static func move(_ selection: PlannerSelection?, by delta: Int, in snapshot: PlannerSnapshot) -> PlannerSelection? {
        let column = selection?.column ?? .days
        let keys = snapshot.content(column).keys
        guard !keys.isEmpty else { return nil }
        let current = selection.flatMap { s in keys.firstIndex(of: s.key) }
        let next: Int
        if let current {
            next = min(max(current + delta, 0), keys.count - 1)
        } else {
            next = delta < 0 ? keys.count - 1 : 0
        }
        return PlannerSelection(column: column, key: keys[next])
    }

    /// The selected task left the list (it faded out): select the one that
    /// took its place, else the one above it; `nil` when none is left.
    static func neighbor(of selection: PlannerSelection, from old: PlannerSnapshot, in new: PlannerSnapshot) -> PlannerSelection? {
        let content = new.content(selection.column)
        if content.row(of: selection.key) != nil { return selection }
        let keys = old.content(selection.column).keys
        guard let i = keys.firstIndex(of: selection.key) else { return nil }
        let after = keys[(i + 1)...].first { content.row(of: $0) != nil }
        let before = keys[..<i].last { content.row(of: $0) != nil }
        return (after ?? before).map { PlannerSelection(column: selection.column, key: $0) }
    }

    /// ← (Unplanned) / → (Days): the column's first task; `nil` (nothing
    /// changes) when it is empty.
    static func switchColumn(to column: PlannerColumn, in snapshot: PlannerSnapshot) -> PlannerSelection? {
        snapshot.content(column).keys.first.map { PlannerSelection(column: column, key: $0) }
    }
}

// MARK: - Planning rules

enum PlannerRules {
    /// ⌃] (`later`) / ⌃[: the task's new day, or `nil` for no change
    /// (planner.rs:632-645). Later: undated or overdue → today, else the
    /// next day. Earlier: undated, today or before → nothing, else the day
    /// before.
    static func shiftedDay(_ day: LocalDate?, later: Bool, today: LocalDate) -> LocalDate? {
        switch (day, later) {
        case (nil, true): return today
        case (nil, false): return nil
        case (let d?, true): return d < today ? today : d.adding(days: 1)
        case (let d?, false): return d <= today ? nil : d.adding(days: -1)
        }
    }

    /// The header's ‹ (−7) / Today (0) / › (+7): never before today.
    static func shiftedAnchor(_ anchor: LocalDate, by days: Int, today: LocalDate) -> LocalDate {
        guard days != 0, let moved = anchor.adding(days: days) else { return today }
        return max(moved, today)
    }

    /// After planning a task for `day`: if the day isn't among the 14
    /// shown, they start at that day (or today, if it is in the past).
    static func anchor(_ anchor: LocalDate, showing day: LocalDate?, today: LocalDate) -> LocalDate {
        guard let day else { return anchor }
        let end = anchor.adding(days: PlannerLayout.dayCount) ?? anchor
        guard day < anchor || day >= end else { return anchor }
        return max(day, today)
    }

    /// The column a task planned for `day` shows in.
    static func column(for day: LocalDate?) -> PlannerColumn {
        day == nil ? .unplanned : .days
    }
}

// MARK: - Context menu

/// A day the context menu offers.
struct PlannerDayChoice: Hashable, Sendable {
    var title: String
    var day: LocalDate
}

enum PlannerMenu {
    /// Today, Tomorrow, This Weekend (the next Saturday, today included),
    /// Next Week (the next Monday, today excluded).
    static func quickChoices(today: LocalDate) -> [PlannerDayChoice] {
        [
            PlannerDayChoice(title: "Today", day: today),
            PlannerDayChoice(title: "Tomorrow", day: today.adding(days: 1) ?? today),
            PlannerDayChoice(title: "This Weekend", day: nextWeekday(.saturday, after: today, inclusive: true)),
            PlannerDayChoice(title: "Next Week", day: nextWeekday(.monday, after: today, inclusive: false)),
        ]
    }

    /// The five days after tomorrow, "Wednesday 18".
    static func nextDays(today: LocalDate) -> [PlannerDayChoice] {
        (2..<7).compactMap { i in
            today.adding(days: i).map { PlannerDayChoice(title: "\(PlannerDates.weekdayName($0.weekday)) \($0.day)", day: $0) }
        }
    }

    /// The next `weekday` after `today`, or today itself if `inclusive`.
    static func nextWeekday(_ weekday: Weekday, after today: LocalDate, inclusive: Bool) -> LocalDate {
        let start = inclusive ? 0 : 1
        return (start..<start + 7).lazy.compactMap { today.adding(days: $0) }.first { $0.weekday == weekday } ?? today
    }

    /// "Plan for Tomorrow in" (the list picker's header).
    static func pickerHeader(day: LocalDate, today: LocalDate) -> String {
        "Plan for \(PlannerDates.dayTitle(day, today: today).title) in"
    }
}

// MARK: - Status line

/// The Reminders status in the header (planner.rs:1048-1072), shown only
/// when the sync is on.
enum PlannerStatus: Equatable, Sendable {
    case hidden
    /// "Reminders: <error>".
    case error(String)
    /// Access never asked: "Allow…".
    case needsAccess
    /// Denied or restricted: "Open Privacy Settings…".
    case noAccess

    init(state: SyncState, syncOn: Bool) {
        guard syncOn else {
            self = .hidden
            return
        }
        switch state.access {
        case .full?, nil: self = state.error.map { .error($0) } ?? .hidden
        case .notDetermined?: self = .needsAccess
        default: self = .noAccess
        }
    }

    var text: String? {
        switch self {
        case .hidden: nil
        case .error(let e): "Reminders: \(e)"
        case .needsAccess: "Reminders sync needs access to Reminders."
        case .noAccess: "Konijn can’t access Reminders."
        }
    }

    var button: String? {
        switch self {
        case .needsAccess: "Allow…"
        case .noAccess: "Open Privacy Settings…"
        default: nil
        }
    }
}

// MARK: - Dates

/// Date labels, in English like the Rust app (chrono formats), whatever
/// the system language.
enum PlannerDates {
    static let weekdays = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
        "December",
    ]

    static func weekdayName(_ w: Weekday) -> String { weekdays[w.rawValue - 1] }
    static func monthName(_ m: Int) -> String { months[(m - 1) % 12] }
    static func shortMonthName(_ m: Int) -> String { String(monthName(m).prefix(3)) }

    /// "16 November".
    static func dayMonth(_ d: LocalDate) -> String { "\(d.day) \(monthName(d.month))" }

    /// A day section's title and subtitle (planner.rs:1163-1173): "Today"
    /// or "Tomorrow" with "Monday, 16 November"; later days the weekday
    /// with "16 November".
    static func dayTitle(_ day: LocalDate, today: LocalDate) -> (title: String, subtitle: String) {
        let offset = day.days(since: today)
        let weekday = weekdayName(day.weekday)
        let title = offset == 0 ? "Today" : offset == 1 ? "Tomorrow" : weekday
        let subtitle = offset <= 1 ? "\(weekday), \(dayMonth(day))" : dayMonth(day)
        return (title, subtitle)
    }

    /// "16 Nov", or "16 Nov 2027" outside the current year.
    static func shortDate(_ d: LocalDate, today: LocalDate) -> String {
        let s = "\(d.day) \(shortMonthName(d.month))"
        return d.year == today.year ? s : "\(s) \(d.year)"
    }

    /// The header's "16 November – 29 November".
    static func range(anchor: LocalDate) -> String {
        let end = anchor.adding(days: PlannerLayout.dayCount - 1) ?? anchor
        return "\(dayMonth(anchor)) – \(dayMonth(end))"
    }

    /// "09:30" (24-hour, like the Rust app).
    static func time(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let h = c.hour ?? 0, m = c.minute ?? 0
        return (h < 10 ? "0\(h)" : "\(h)") + ":" + (m < 10 ? "0\(m)" : "\(m)")
    }

    /// A reminder's time, "09:30" like the events'.
    static func time(_ t: TimeOfDay) -> String {
        let h = t.hour, m = t.minute
        return (h < 10 ? "0\(h)" : "\(h)") + ":" + (m < 10 ? "0\(m)" : "\(m)")
    }

    /// The day's local midnight and the next one (safe across DST gaps).
    static func bounds(of day: LocalDate, calendar: Calendar) -> (start: Date, end: Date) {
        func midnight(_ d: LocalDate) -> Date {
            var c = d.dateComponents
            c.hour = 12
            let noon = calendar.date(from: c) ?? Date(timeIntervalSince1970: 0)
            return calendar.startOfDay(for: noon)
        }
        return (midnight(day), midnight(day.adding(days: 1) ?? day))
    }

    /// The events overlapping `day`, all-day ones first, then by start
    /// (planner.rs:1202-1207).
    static func events(_ events: [CalendarEvent], on day: LocalDate, calendar: Calendar) -> [CalendarEvent] {
        let (start, end) = bounds(of: day, calendar: calendar)
        return events.enumerated()
            .filter { $0.element.start < end && $0.element.end > start }
            .sorted { a, b in
                if a.element.allDay != b.element.allDay { return a.element.allDay }
                if a.element.start != b.element.start { return a.element.start < b.element.start }
                return a.offset < b.offset
            }
            .map(\.element)
    }
}
#endif
