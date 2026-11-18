// What the sync exchanges with Reminders and Calendar: plain Sendable values
// (no EventKit object ever leaves the EventKit queue), and the protocols a
// sync pass and the engine talk to (`EventKitBridge`, or a fake in tests).

public import Foundation
public import KonijnMarkdown

/// Authorization for reminders or calendar events.
public enum Access: Sendable, Hashable, CustomStringConvertible {
    case notDetermined
    case restricted
    case denied
    case writeOnly
    case full

    /// The Rust names (the self-test log prints them).
    public var description: String {
        switch self {
        case .notDetermined: "NotDetermined"
        case .restricted: "Restricted"
        case .denied: "Denied"
        case .writeOnly: "WriteOnly"
        case .full: "Full"
        }
    }
}

/// Hour and minute of a reminder's due date.
public struct TimeOfDay: Sendable, Hashable {
    public var hour: Int
    public var minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = hour
        self.minute = minute
    }
}

/// An sRGB colour, components 0…1.
public struct RGBColor: Sendable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// For calendars whose colour can't be read.
    public static let grey = RGBColor(red: 0.6, green: 0.6, blue: 0.6)
}

/// A snapshot of one reminder.
public struct ReminderData: Sendable, Hashable {
    /// `calendarItemIdentifier`: stable on this Mac.
    public var identifier: String
    /// `calendarItemExternalIdentifier`: the server-side id, shared across devices.
    public var externalID: String?
    /// `calendarIdentifier` of the list the reminder is in.
    public var listID: String
    public var title: String
    /// Year/month/day of the due date components, as stored (no time zone conversion).
    public var day: LocalDate?
    /// Hour/minute of the due date components when the reminder has a time.
    public var time: TimeOfDay?
    public var completed: Bool
    /// Day of `completionDate` in the local time zone.
    public var completionDay: LocalDate?
    /// EventKit priority: 0 none, 1 high … 9 low.
    public var priority: Int
    public var url: String?
    /// `lastModifiedDate`, seconds since 1970.
    public var modified: Double?

    public init(
        identifier: String, externalID: String? = nil, listID: String, title: String, day: LocalDate? = nil,
        time: TimeOfDay? = nil, completed: Bool = false, completionDay: LocalDate? = nil, priority: Int = 0,
        url: String? = nil, modified: Double? = nil
    ) {
        self.identifier = identifier
        self.externalID = externalID
        self.listID = listID
        self.title = title
        self.day = day
        self.time = time
        self.completed = completed
        self.completionDay = completionDay
        self.priority = priority
        self.url = url
        self.modified = modified
    }
}

/// A reminder list (an `EKCalendar` that holds reminders).
public struct ReminderList: Sendable, Hashable, Identifiable {
    /// `calendarIdentifier`.
    public var id: String
    public var title: String
    /// The account the list lives in (iCloud, On My Mac, …).
    public var source: String
    public var writable: Bool
    public var color: RGBColor?

    public init(id: String, title: String, source: String = "", writable: Bool = true, color: RGBColor? = nil) {
        self.id = id
        self.title = title
        self.source = source
        self.writable = writable
        self.color = color
    }
}

/// A calendar event occurrence.
public struct CalendarEvent: Sendable, Hashable {
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    /// The calendar's colour (grey if it can't be read).
    public var color: RGBColor
    /// The calendar's title.
    public var calendar: String

    public init(title: String, start: Date, end: Date, allDay: Bool, color: RGBColor = .grey, calendar: String = "") {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.color = color
        self.calendar = calendar
    }
}

/// Fields to write; `nil` leaves a field unchanged.
public struct ReminderPatch: Sendable, Hashable {
    public var title: String?
    /// `.some(nil)` clears the due date.
    public var day: LocalDate??
    public var completed: Bool?
    /// 0…9; anything larger is rejected.
    public var priority: Int?
    /// `.some(nil)` (or an empty string) clears the URL.
    public var url: String??
    /// Move the reminder to the list with this id (`update` only; `create`
    /// takes the list as its own argument).
    public var list: String?

    public init(
        title: String? = nil, day: LocalDate?? = nil, completed: Bool? = nil, priority: Int? = nil,
        url: String?? = nil, list: String? = nil
    ) {
        self.title = title
        self.day = day
        self.completed = completed
        self.priority = priority
        self.url = url
        self.list = list
    }

    /// Nothing to write.
    public var isEmpty: Bool { self == ReminderPatch() }
}

/// How to find a reminder: by identifier first, then external identifier,
/// then URL.
public struct ReminderKey: Sendable, Hashable {
    public var identifier: String
    public var externalID: String?
    public var url: String?

    public init(identifier: String, externalID: String? = nil, url: String? = nil) {
        self.identifier = identifier
        self.externalID = externalID
        self.url = url
    }
}

/// A failure talking to Reminders or Calendar, or of a sync pass, as the
/// message the UI shows.
public struct SyncError: Error, Hashable, CustomStringConvertible {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// What a sync pass needs from Reminders (Rust trait `Reminders`). Every
/// call blocks; errors are `SyncError`s. Implementations fail every call
/// without full access, so a missing permission never reads as "everything
/// was deleted".
public protocol RemindersService {
    /// Every reminder list, writable ones first.
    func lists() throws -> [ReminderList]
    /// The list with `id` if it exists. If it was deleted: Reminders' own
    /// default list. Without an `id` (the first sync of a vault): a writable
    /// list called `title`, made if there is none.
    func ensureList(id: String?, title: String) throws -> ReminderList
    func listExists(_ id: String) throws -> Bool
    /// Look reminders up; same length and order as `keys`, `nil` where
    /// nothing was found.
    func get(_ keys: [ReminderKey]) throws -> [ReminderData?]
    func create(in listID: String, _ patch: ReminderPatch) throws -> ReminderData
    /// Apply the patch to a fresh copy of the reminder and save; fails if
    /// the reminder is gone.
    func update(_ identifier: String, _ patch: ReminderPatch) throws -> ReminderData
    /// Succeeds if the reminder is already gone.
    func delete(_ identifier: String) throws
}

/// Everything the engine and the planner need: reminders, access and
/// calendar events.
public protocol RemindersBackend: RemindersService, Sendable {
    /// Current Reminders authorization; never prompts.
    func remindersAccess() -> Access
    /// Ask for full Reminders access (the system prompt, the first time);
    /// returns the resulting status.
    func requestRemindersAccess() -> Access
    /// Current Calendar authorization; never prompts.
    func calendarAccess() -> Access
    /// Ask for full Calendar access; returns the resulting status.
    func requestCalendarAccess() -> Access
    /// Events overlapping `[from 00:00, to + 1 00:00)` local time in every
    /// calendar, sorted by start, end, title.
    func events(from: LocalDate, to: LocalDate) throws -> [CalendarEvent]
    /// Reminders with a due day, in every list, for the planner: the open
    /// ones due on or before `to` (overdue ones too) and the done ones due
    /// within `from…to`. Sorted by day, time, title.
    func dueReminders(from: LocalDate, to: LocalDate) throws -> [ReminderData]
}

/// Reminders that weren't made from notes, for the planner, and every list
/// (for their names and colours).
public struct OtherReminders: Sendable, Equatable {
    public var reminders: [ReminderData]
    public var lists: [ReminderList]

    public init(reminders: [ReminderData] = [], lists: [ReminderList] = []) {
        self.reminders = reminders
        self.lists = lists
    }

    /// Whether a reminder belongs to a note's task: it links back to one
    /// (`konijn://task/…`) or the sync paired it (`linked`).
    public static func isFromNote(_ reminder: ReminderData, linked: Set<String>) -> Bool {
        linked.contains(reminder.identifier) || reminder.url.flatMap(KonijnTasks.blockID(fromURL:)) != nil
    }

    /// Sorted by day, open first, the ones without a time first, time, title.
    public static func sorted(_ list: [ReminderData]) -> [ReminderData] {
        list.sorted { a, b in
            switch (a.day, b.day) {
            case let (x?, y?) where x != y: return x < y
            case (nil, _?): return true
            case (_?, nil): return false
            default: break
            }
            if a.completed != b.completed { return !a.completed }
            switch (a.time, b.time) {
            case (nil, _?): return true
            case (_?, nil): return false
            case let (x?, y?) where x != y: return (x.hour, x.minute) < (y.hour, y.minute)
            default: break
            }
            if a.title != b.title { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            return a.identifier < b.identifier
        }
    }
}
