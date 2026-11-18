import Foundation
import KonijnCore
import KonijnMarkdown
import Testing

@testable import KonijnSync

func d(_ s: String) -> LocalDate { LocalDate(s)! }

/// A fresh, canonical (symlink-free) temporary folder.
func tempDir(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-sync-\(name)-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return URL(filePath: SyncStore.canonicalPath(dir))
}

/// Rust `str::lines`: no trailing empty line.
func lines(_ s: String) -> [String] {
    var l = TaskFile.splitLines(s)
    if l.last == "" { l.removeLast() }
    return l
}

/// The block id at the end of a line.
func idOf(_ line: String) -> String {
    let caret = line.lastIndex(of: "^")!
    return line[line.index(after: caret)...].trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Reminders in memory (the Rust tests' `Fake`), with switches for failures
/// and access, safe to use from the engine's thread.
final class Fake: RemindersBackend, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var _listIDs: [String] = []
    private var _items: [ReminderData] = []
    private var _next = 0
    private var _clock = 0.0
    private var _calls = 0
    private var _failing: Set<String> = []
    private var _access: Access = .full
    private var _accessAfterRequest: Access = .full
    private var _accessRequests = 0
    private var _calendarAccess: Access = .full
    private var _calendarRequests = 0
    private var _events: [CalendarEvent] = []

    func locked<T>(_ f: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try f()
    }

    var listIDs: [String] {
        get { locked { _listIDs } }
        set { locked { _listIDs = newValue } }
    }
    var items: [ReminderData] {
        get { locked { _items } }
        set { locked { _items = newValue } }
    }
    /// Calls of the reminder and calendar methods (not access checks).
    var calls: Int { locked { _calls } }
    /// Method names that throw.
    var failing: Set<String> {
        get { locked { _failing } }
        set { locked { _failing = newValue } }
    }
    var access: Access {
        get { locked { _access } }
        set { locked { _access = newValue } }
    }
    var accessAfterRequest: Access {
        get { locked { _accessAfterRequest } }
        set { locked { _accessAfterRequest = newValue } }
    }
    var accessRequests: Int { locked { _accessRequests } }
    var calendarAccessValue: Access {
        get { locked { _calendarAccess } }
        set { locked { _calendarAccess = newValue } }
    }
    var calendarRequests: Int { locked { _calendarRequests } }
    var eventList: [CalendarEvent] {
        get { locked { _events } }
        set { locked { _events = newValue } }
    }

    private func enter(_ name: String) throws {
        _calls += 1
        if _failing.contains(name) { throw SyncError("\(name) failed") }
    }

    /// Reminder edits are always "newer" than the notes in these tests
    /// unless a test says otherwise.
    private func tick() -> Double {
        _clock += 1
        return 1e12 + _clock
    }

    func find(_ title: String) -> ReminderData {
        guard let r = items.first(where: { $0.title == title }) else {
            Issue.record("no reminder \(title)")
            return ReminderData(identifier: "", listID: "", title: "")
        }
        return r
    }

    func edit(_ title: String, _ f: (inout ReminderData) -> Void) {
        locked {
            let m = tick()
            guard let i = _items.firstIndex(where: { $0.title == title }) else { return }
            f(&_items[i])
            _items[i].modified = m
        }
    }

    // RemindersService

    func lists() throws -> [ReminderList] {
        try locked {
            try enter("lists")
            return _listIDs.map { ReminderList(id: $0, title: $0, source: "iCloud", writable: true) }
        }
    }

    func ensureList(id: String?, title: String) throws -> ReminderList {
        try locked {
            try enter("ensureList")
            let chosen: String
            if let id, _listIDs.contains(id) {
                chosen = id
            } else if id != nil, !_listIDs.isEmpty {
                // A deleted list's place goes to "Reminders' default list".
                chosen = _listIDs[0]
            } else {
                _next += 1
                chosen = "L\(_next)"
                _listIDs.append(chosen)
            }
            return ReminderList(id: chosen, title: title, source: "iCloud", writable: true)
        }
    }

    func listExists(_ id: String) throws -> Bool {
        try locked {
            try enter("listExists")
            return _listIDs.contains(id)
        }
    }

    func get(_ keys: [ReminderKey]) throws -> [ReminderData?] {
        try locked {
            try enter("get")
            return keys.map { k in
                _items.first { $0.identifier == k.identifier } ?? _items.first { k.url != nil && $0.url.map(KonijnTasks.canonicalURL) == k.url.map(KonijnTasks.canonicalURL) }
            }
        }
    }

    func create(in listID: String, _ patch: ReminderPatch) throws -> ReminderData {
        try locked {
            try enter("create")
            _next += 1
            let r = ReminderData(
                identifier: "R\(_next)", listID: listID, title: patch.title ?? "", day: patch.day ?? nil,
                completed: patch.completed ?? false, priority: patch.priority ?? 0, url: patch.url ?? nil,
                modified: 0)
            _items.append(r)
            return r
        }
    }

    func update(_ identifier: String, _ patch: ReminderPatch) throws -> ReminderData {
        try locked {
            try enter("update")
            guard let i = _items.firstIndex(where: { $0.identifier == identifier }) else { throw SyncError("gone") }
            if let t = patch.title { _items[i].title = t }
            if let day = patch.day { _items[i].day = day }
            if let c = patch.completed { _items[i].completed = c }
            if let p = patch.priority { _items[i].priority = p }
            if let l = patch.list { _items[i].listID = l }
            _items[i].modified = 0
            return _items[i]
        }
    }

    func delete(_ identifier: String) throws {
        try locked {
            try enter("delete")
            _items.removeAll { $0.identifier == identifier }
        }
    }

    // RemindersBackend

    func remindersAccess() -> Access { access }

    func requestRemindersAccess() -> Access {
        locked {
            _accessRequests += 1
            _access = _accessAfterRequest
            return _access
        }
    }

    func calendarAccess() -> Access { calendarAccessValue }

    func requestCalendarAccess() -> Access {
        locked {
            _calendarRequests += 1
            _calendarAccess = .full
            return _calendarAccess
        }
    }

    func events(from: LocalDate, to: LocalDate) throws -> [CalendarEvent] {
        try locked {
            try enter("events")
            return _events
        }
    }

    func dueReminders(from: LocalDate, to: LocalDate) throws -> [ReminderData] {
        try locked {
            try enter("dueReminders")
            return OtherReminders.sorted(_items.filter { r in
                guard let day = r.day else { return false }
                return r.completed ? day >= from && day <= to : day <= to
            })
        }
    }
}

/// A vault in a temporary folder, the fake, and a store in memory (the Rust
/// tests' `Env`).
final class Env {
    let root: URL
    let fake = Fake()
    var store: SyncStore
    var index = TaskIndex()
    var now: Int64 = 1_000
    let today = d("2026-11-13")

    init(_ name: String) {
        root = tempDir("engine-\(name)")
        store = SyncStore(vault: root.path(percentEncoded: false))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ name: String) -> URL { root.appending(path: name) }

    func write(_ name: String, _ text: String) {
        let u = url(name)
        try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: u)
    }

    func read(_ name: String) -> String {
        (try? String(contentsOf: url(name), encoding: .utf8)) ?? ""
    }

    /// A pass that must not report errors.
    @discardableResult
    func pass(sourceLocation: SourceLocation = #_sourceLocation) throws -> PassReport {
        let r = try rawPass()
        #expect(r.errors.isEmpty, "\(r.errors)", sourceLocation: sourceLocation)
        return r
    }

    func rawPass() throws -> PassReport {
        try SyncPass.run(api: fake, root: root, store: &store, index: &index, now: now, today: today)
    }

    func later(_ secs: Int64) {
        now += secs
    }
}

/// Wait until `condition` holds (or a few seconds pass).
func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}
