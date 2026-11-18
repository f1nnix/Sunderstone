// The bridge to Apple's EventKit: Reminders (read/write) and Calendar events
// (read-only). Rust `tasks/eventkit.rs`.
//
// Threading: EventKit objects are not thread-safe, so exactly one
// `EKEventStore` exists, created (lazily, on the first call) and used only
// on the bridge's serial queue. Every method runs its job on that queue,
// inside an autorelease pool, and blocks the caller until it is done; only
// plain Sendable values (`ReminderData`, `ReminderList`, …) come back. Call
// the methods from a background thread, never from the main thread.
//
// EventKit's asynchronous APIs (fetching every reminder, access prompts) are
// awaited on the queue with a timeout, so a callback that never arrives
// becomes an error (or the current access status) instead of a hang.
//
// Every change to the store (made here, in Reminders/Calendar, or by iCloud)
// posts `EKEventStoreChanged`; `onChange` runs for each one, on whatever
// thread EventKit posts it from. Keep it cheap (the engine just pokes).
//
// Reminder and event calls fail unless the app has *full* access, so a
// missing permission is never mistaken for "everything was deleted".
//
// The app's Info.plist needs `NSRemindersFullAccessUsageDescription` and
// `NSCalendarsFullAccessUsageDescription`, or macOS terminates the app as
// soon as access is requested.

public import Foundation
public import KonijnMarkdown
@preconcurrency import EventKit
import CoreGraphics
import Synchronization

public final class EventKitBridge: RemindersBackend, @unchecked Sendable {
    /// How long to wait for EventKit's asynchronous callbacks.
    static let callbackTimeout: TimeInterval = 30
    /// How long to wait for the user to answer an access prompt.
    static let promptTimeout: TimeInterval = 300

    private let queue = DispatchQueue(label: "app.konijn.eventkit", qos: .utility)
    private let onQueue = DispatchSpecificKey<Bool>()
    /// Only touched on `queue`.
    private var store: EKEventStore?
    /// Only touched on `queue` (and in `deinit`).
    private var observer: (any NSObjectProtocol)?
    private let onChange = Mutex<(@Sendable () -> Void)?>(nil)

    /// `onChange` is called whenever the event store changes.
    public init(onChange: (@Sendable () -> Void)? = nil) {
        queue.setSpecific(key: onQueue, value: true)
        self.onChange.withLock { $0 = onChange }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Replace the change callback.
    public func setOnChange(_ callback: (@Sendable () -> Void)?) {
        onChange.withLock { $0 = callback }
    }

    private func changed() {
        onChange.withLock { $0 }?()
    }

    /// Run `job` on the EventKit queue and wait for it.
    private func call<T>(_ job: (EKEventStore) throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: onQueue) == true {
            return try autoreleasepool { try job(openStore()) }
        }
        return try queue.sync {
            try autoreleasepool { try job(openStore()) }
        }
    }

    /// The store, made on first use. On the queue only.
    private func openStore() -> EKEventStore {
        if let store { return store }
        let s = EKEventStore()
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: s, queue: nil) {
            [weak self] _ in self?.changed()
        }
        store = s
        return s
    }

    // ----- access --------------------------------------------------------

    static func access(_ entity: EKEntityType) -> Access {
        switch EKEventStore.authorizationStatus(for: entity) {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .fullAccess: .full
        case .writeOnly: .writeOnly
        default: .denied
        }
    }

    /// Current Reminders authorization; never prompts.
    public static func remindersAccess() -> Access { access(.reminder) }

    /// Current Calendar authorization; never prompts.
    public static func calendarAccess() -> Access { access(.event) }

    public func remindersAccess() -> Access { Self.remindersAccess() }

    public func calendarAccess() -> Access { Self.calendarAccess() }

    public func requestRemindersAccess() -> Access { requestAccess(.reminder) }

    public func requestCalendarAccess() -> Access { requestAccess(.event) }

    private func requestAccess(_ entity: EKEntityType) -> Access {
        call { store in
            let answered = DispatchSemaphore(value: 0)
            if entity == .reminder {
                store.requestFullAccessToReminders { _, _ in answered.signal() }
            } else {
                store.requestFullAccessToEvents { _, _ in answered.signal() }
            }
            // On timeout the prompt may still be up; report the status as it is now.
            _ = answered.wait(timeout: .now() + Self.promptTimeout)
            // Forget cached state so newly accessible calendars show up.
            store.reset()
            return Self.access(entity)
        }
    }

    static func require(_ entity: EKEntityType) throws {
        guard access(entity) != .full else { return }
        throw SyncError(
            entity == .reminder
                ? "Konijn does not have full access to Reminders" : "Konijn does not have full access to Calendars")
    }

    // ----- reminders -----------------------------------------------------

    public func lists() throws -> [ReminderList] {
        try call { store in
            try Self.require(.reminder)
            let lists = store.calendars(for: .reminder).map(Self.listData)
            return lists.filter(\.writable) + lists.filter { !$0.writable }
        }
    }

    /// The list with `id` if it still exists. If it was deleted, Reminders'
    /// own default list (no list is made again behind the user's back).
    /// Without an `id` (the first sync): a writable list called `title` if
    /// there is one; otherwise a new list called `title` in the account of
    /// the default reminder list (falling back to any account that already
    /// holds reminder lists).
    public func ensureList(id: String?, title: String) throws -> ReminderList {
        try call { store in
            try Self.require(.reminder)
            if let id, let calendar = Self.reminderCalendar(store, id) {
                return Self.listData(calendar)
            }
            // The chosen list was deleted: Reminders' default list takes its place.
            if id != nil, let calendar = store.defaultCalendarForNewReminders(), calendar.allowsContentModifications {
                return Self.listData(calendar)
            }
            // A writable list with that title already exists (another vault's,
            // or one made before): use it rather than making a second one.
            if let existing = store.calendars(for: .reminder).first(where: {
                $0.allowsContentModifications && $0.title == title
            }) {
                return Self.listData(existing)
            }
            // Candidate accounts: the default list's first, then any that already hold lists.
            var sources: [EKSource] = []
            if let source = store.defaultCalendarForNewReminders()?.source as EKSource? {
                sources.append(source)
            }
            for source in store.sources where !source.calendars(for: .reminder).isEmpty {
                sources.append(source)
            }
            var seen = Set<String>()
            var error = "No account can hold reminder lists"
            for source in sources where seen.insert(source.sourceIdentifier).inserted {
                let calendar = EKCalendar(for: .reminder, eventStore: store)
                calendar.title = title
                calendar.source = source
                do {
                    try store.saveCalendar(calendar, commit: true)
                    return Self.listData(calendar)
                } catch let err {
                    error = err.localizedDescription
                }
            }
            throw SyncError(error)
        }
    }

    public func listExists(_ id: String) throws -> Bool {
        try call { store in
            try Self.require(.reminder)
            return Self.reminderCalendar(store, id) != nil
        }
    }

    /// Each key is tried by identifier (the reminder is refreshed; a failed
    /// refresh counts as missing), then by external identifier, then by URL,
    /// the last two against one fetch of all reminders that only happens if
    /// some key needs it.
    public func get(_ keys: [ReminderKey]) throws -> [ReminderData?] {
        try call { store in
            try Self.require(.reminder)
            var found: [ReminderData?] = keys.map { key in
                Self.reminder(store, key.identifier).map(Self.reminderData)
            }
            let fallback = keys.indices.filter { i in
                found[i] == nil && (Self.nonEmpty(keys[i].externalID) != nil || Self.nonEmpty(keys[i].url) != nil)
            }
            if fallback.isEmpty { return found }
            let all = try Self.fetchAllReminders(store)
            var byExternal: [String: Int] = [:]
            var byURL: [String: Int] = [:]
            for (index, reminder) in all.enumerated() {
                if let id = reminder.calendarItemExternalIdentifier as String?, byExternal[id] == nil {
                    byExternal[id] = index
                }
                if let url = Self.itemURL(reminder).map(KonijnTasks.canonicalURL), byURL[url] == nil {
                    byURL[url] = index
                }
            }
            for i in fallback {
                let key = keys[i]
                let index = Self.nonEmpty(key.externalID).flatMap { byExternal[$0] }
                    ?? Self.nonEmpty(key.url).flatMap { byURL[KonijnTasks.canonicalURL($0)] }
                found[i] = index.map { Self.reminderData(all[$0]) }
            }
            return found
        }
    }

    public func create(in listID: String, _ patch: ReminderPatch) throws -> ReminderData {
        try call { store in
            try Self.require(.reminder)
            try EventKitHelpers.validate(patch)
            let url = try Self.parseURL(patch)
            guard let calendar = Self.reminderCalendar(store, listID) else {
                throw SyncError("The reminder list no longer exists")
            }
            guard calendar.allowsContentModifications else { throw SyncError("The reminder list is read-only") }
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = calendar
            Self.apply(reminder, patch, url)
            do {
                try store.save(reminder, commit: true)
            } catch {
                throw SyncError(error.localizedDescription)
            }
            return Self.reminderData(reminder)
        }
    }

    /// Fetch the reminder fresh, move it if the patch names a list, write
    /// only the fields that differ and save only if something changed.
    public func update(_ identifier: String, _ patch: ReminderPatch) throws -> ReminderData {
        try call { store in
            try Self.require(.reminder)
            try EventKitHelpers.validate(patch)
            let url = try Self.parseURL(patch)
            guard let reminder = Self.reminder(store, identifier) else {
                throw SyncError("The reminder no longer exists")
            }
            if let list = patch.list {
                guard let calendar = Self.reminderCalendar(store, list) else {
                    throw SyncError("The reminder list no longer exists")
                }
                guard calendar.allowsContentModifications else { throw SyncError("The reminder list is read-only") }
                if (reminder.calendar as EKCalendar?)?.calendarIdentifier != list {
                    reminder.calendar = calendar
                }
            }
            Self.apply(reminder, patch, url)
            if reminder.hasChanges {
                do {
                    try store.save(reminder, commit: true)
                } catch {
                    // The store hands out the same object again later; drop the failed edits.
                    reminder.rollback()
                    throw SyncError(error.localizedDescription)
                }
            }
            return Self.reminderData(reminder)
        }
    }

    /// Succeeds if the reminder is already gone.
    public func delete(_ identifier: String) throws {
        try call { store in
            try Self.require(.reminder)
            guard let reminder = Self.reminder(store, identifier) else { return }
            do {
                try store.remove(reminder, commit: true)
            } catch {
                throw SyncError(error.localizedDescription)
            }
        }
    }

    /// Delete a reminder list and everything in it; succeeds if it is
    /// already gone. Only the self-test uses this, for the lists it made.
    public func deleteList(_ id: String) throws {
        try call { store in
            try Self.require(.reminder)
            guard let calendar = Self.reminderCalendar(store, id) else { return }
            do {
                try store.removeCalendar(calendar, commit: true)
            } catch {
                throw SyncError(error.localizedDescription)
            }
        }
    }

    // ----- events --------------------------------------------------------

    public func events(from: LocalDate, to: LocalDate) throws -> [CalendarEvent] {
        try call { store in
            try Self.require(.event)
            guard from <= to, let after = to.adding(days: 1) else { return [] }
            let start = EventKitHelpers.localMidnight(from)
            let end = EventKitHelpers.localMidnight(after)
            let predicate = store.predicateForEvents(
                withStart: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end), calendars: nil)
            var events = store.events(matching: predicate).compactMap(Self.eventData).filter {
                EventKitHelpers.overlaps($0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970, start, end)
            }
            events.sort { a, b in
                if a.start != b.start { return a.start < b.start }
                if a.end != b.end { return a.end < b.end }
                return a.title.utf8.lexicographicallyPrecedes(b.title.utf8)
            }
            return events
        }
    }

    // ----- the planner's other reminders ------------------------------------

    public func dueReminders(from: LocalDate, to: LocalDate) throws -> [ReminderData] {
        try call { store in
            try Self.require(.reminder)
            guard from <= to, let after = to.adding(days: 1), let since = from.adding(days: -62) else { return [] }
            let end = Date(timeIntervalSince1970: EventKitHelpers.localMidnight(after))
            // Open: everything due before the end (overdue ones too).
            let open = try Self.fetchReminders(
                store, store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: end, calendars: nil))
            // Done: completed lately (a done reminder's day is its due day).
            let done = try Self.fetchReminders(
                store, store.predicateForCompletedReminders(
                    withCompletionDateStarting: Date(timeIntervalSince1970: EventKitHelpers.localMidnight(since)),
                    ending: nil, calendars: nil))
            var out = open.map(Self.reminderData).filter { $0.day.map { $0 <= to } ?? false }
            out += done.map(Self.reminderData).filter { d in d.day.map { $0 >= from && $0 <= to } ?? false }
            return OtherReminders.sorted(out)
        }
    }

    // ----- helpers (on the queue) ------------------------------------------

    /// The reminder calendar with `id`, if it exists.
    static func reminderCalendar(_ store: EKEventStore, _ id: String) -> EKCalendar? {
        guard !id.isEmpty, let calendar = store.calendar(withIdentifier: id),
            calendar.allowedEntityTypes.contains(.reminder)
        else { return nil }
        return calendar
    }

    /// The reminder with `identifier`, refreshed from the database; `nil` if
    /// there is no such reminder or it can no longer be refreshed.
    static func reminder(_ store: EKEventStore, _ identifier: String) -> EKReminder? {
        guard !identifier.isEmpty, let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder,
            reminder.refresh()
        else { return nil }
        return reminder
    }

    private final class Fetched: @unchecked Sendable {
        var reminders: [EKReminder]??
    }

    /// Every reminder in every list, fetched once.
    static func fetchAllReminders(_ store: EKEventStore) throws -> [EKReminder] {
        try fetchReminders(store, store.predicateForReminders(in: nil))
    }

    /// The reminders matching `predicate`, waiting (with a timeout) for EventKit.
    static func fetchReminders(_ store: EKEventStore, _ predicate: NSPredicate) throws -> [EKReminder] {
        let box = Fetched()
        let done = DispatchSemaphore(value: 0)
        let request = store.fetchReminders(matching: predicate) { reminders in
            box.reminders = .some(reminders)
            done.signal()
        }
        if done.wait(timeout: .now() + callbackTimeout) == .timedOut {
            store.cancelFetchRequest(request)
            throw SyncError("Timed out fetching reminders")
        }
        guard let reminders = box.reminders ?? nil else { throw SyncError("EventKit could not fetch reminders") }
        return reminders
    }

    enum URLChange { case keep, clear, set(URL) }

    /// The patch's URL: `keep`, `clear` (also for an empty string), or a URL.
    static func parseURL(_ patch: ReminderPatch) throws -> URLChange {
        switch patch.url {
        case nil: return .keep
        case .some(nil): return .clear
        case .some(let s?):
            if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .clear }
            guard let url = URL(string: s) else { throw SyncError("Invalid URL: \(s)") }
            return .set(url)
        }
    }

    /// Write the fields of `patch` that differ from the reminder's values.
    static func apply(_ reminder: EKReminder, _ patch: ReminderPatch, _ url: URLChange) {
        if let title = patch.title, itemTitle(reminder) != title {
            reminder.title = title
        }
        if let day = patch.day {
            setDay(reminder, day)
        }
        // Only on a real change, so an existing completion date is never reset to now.
        if let completed = patch.completed, reminder.isCompleted != completed {
            reminder.isCompleted = completed
        }
        if let priority = patch.priority, reminder.priority != priority {
            reminder.priority = priority
        }
        switch url {
        case .keep: break
        case .clear:
            if itemURL(reminder) != nil { reminder.url = nil }
        case .set(let u):
            if u.absoluteString != itemURL(reminder) { reminder.url = u }
        }
    }

    /// Set (or with `nil` clear) the due day, keeping its time of day and
    /// moving the start date and absolute alarms along.
    static func setDay(_ reminder: EKReminder, _ day: LocalDate?) {
        let due = reminder.dueDateComponents
        let start = reminder.startDateComponents
        let oldDay = due.flatMap(componentsDay)
        guard let day else {
            if due != nil { reminder.dueDateComponents = nil }
            if start != nil { reminder.startDateComponents = nil }
            for alarm in reminder.alarms ?? [] where alarm.absoluteDate != nil {
                reminder.removeAlarm(alarm)
            }
            return
        }
        if oldDay == day { return }
        reminder.dueDateComponents = movedComponents(due, day)
        guard let oldDay else { return }
        let days = day.days(since: oldDay)
        if let start, let startDay = componentsDay(start).flatMap({ EventKitHelpers.shiftDate($0, days) }) {
            reminder.startDateComponents = movedComponents(start, startDay)
        }
        shiftAlarms(reminder, days)
    }

    /// Move every absolute alarm by `days` calendar days. Alarms are
    /// replaced with edited copies: setting the list is what EventKit tracks
    /// as a change, and an alarm may only belong to one item.
    static func shiftAlarms(_ reminder: EKReminder, _ days: Int) {
        let alarms = reminder.alarms ?? []
        guard days != 0, alarms.contains(where: { $0.absoluteDate != nil }) else { return }
        reminder.alarms = alarms.map { alarm in
            let copy = alarm.copy() as! EKAlarm
            if let date = alarm.absoluteDate {
                copy.absoluteDate = Date(
                    timeIntervalSince1970: EventKitHelpers.shiftDays(date.timeIntervalSince1970, days))
            }
            return copy
        }
    }

    /// Gregorian components for `day` (EventKit raises an exception for
    /// other calendars), keeping `old`'s hour, minute and time zone when it
    /// has a time; date-only (floating) otherwise.
    static func movedComponents(_ old: DateComponents?, _ day: LocalDate) -> DateComponents {
        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian)
        c.year = day.year
        c.month = day.month
        c.day = day.day
        if let old, let hour = old.hour {
            c.hour = hour
            c.minute = old.minute ?? 0
            c.timeZone = old.timeZone
        }
        return c
    }

    static func componentsDay(_ c: DateComponents) -> LocalDate? {
        EventKitHelpers.dateFromParts(c.year, c.month, c.day)
    }

    static func reminderData(_ reminder: EKReminder) -> ReminderData {
        let due = reminder.dueDateComponents
        return ReminderData(
            identifier: reminder.calendarItemIdentifier,
            externalID: reminder.calendarItemExternalIdentifier as String?,
            listID: (reminder.calendar as EKCalendar?)?.calendarIdentifier ?? "",
            title: itemTitle(reminder),
            day: due.flatMap(componentsDay),
            time: due.flatMap { EventKitHelpers.timeFromParts($0.hour, $0.minute) },
            completed: reminder.isCompleted,
            completionDay: reminder.completionDate.flatMap { EventKitHelpers.localDay($0.timeIntervalSince1970) },
            priority: min(max(reminder.priority, 0), 9),
            url: itemURL(reminder),
            modified: reminder.lastModifiedDate?.timeIntervalSince1970)
    }

    static func listData(_ calendar: EKCalendar) -> ReminderList {
        ReminderList(
            id: calendar.calendarIdentifier, title: calendar.title,
            source: (calendar.source as EKSource?)?.title ?? "", writable: calendar.allowsContentModifications,
            color: color(calendar))
    }

    static func eventData(_ event: EKEvent) -> CalendarEvent? {
        guard let start = event.startDate as Date? else { return nil }
        let end = (event.endDate as Date?) ?? start
        let calendar = event.calendar as EKCalendar?
        return CalendarEvent(
            title: itemTitle(event), start: start, end: end, allDay: event.isAllDay,
            color: calendar.flatMap(color) ?? .grey, calendar: calendar?.title ?? "")
    }

    /// The calendar's colour in sRGB.
    static func color(_ calendar: EKCalendar) -> RGBColor? {
        guard let cg = calendar.cgColor as CGColor?, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
            let converted = cg.converted(to: srgb, intent: .defaultIntent, options: nil),
            let c = converted.components, c.count >= 3
        else { return nil }
        return RGBColor(
            red: EventKitHelpers.unit(Double(c[0])), green: EventKitHelpers.unit(Double(c[1])),
            blue: EventKitHelpers.unit(Double(c[2])))
    }

    /// The item's title (EventKit's `title` is null_resettable; nil reads as empty).
    static func itemTitle(_ item: EKCalendarItem) -> String {
        (item.title as String?) ?? ""
    }

    static func itemURL(_ item: EKCalendarItem) -> String? {
        item.url?.absoluteString
    }

    static func nonEmpty(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty ? nil : $0 }
    }
}
