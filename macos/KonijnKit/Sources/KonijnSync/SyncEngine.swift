// The Reminders sync loop (Rust `tasks/engine.rs` thread, `tasks/mod.rs`).
//
// A dedicated thread ("konijn-reminders") waits for messages, lets bursts
// settle (300 ms without a message), and runs a pass (`SyncPass.run`) when
// the sync is on, a vault is open and the app has full access. Passes are
// triggered by changes in the vault, EventKit's change notification, the
// app (planner edits, settings, window activation) and every 30 s as a
// safety net (sooner while a disappearance's grace period runs).
//
// The state (`SyncState`) is published to the main actor through the
// `onUpdate` callback whenever it changes (coalesced: the callback gets the
// latest state). `state` can be read from any thread.

public import Foundation
public import KonijnCore
public import KonijnMarkdown
import Synchronization

/// Sync status, for Settings and the planner.
public struct SyncState: Sendable, Equatable {
    /// The sync is switched on (and this isn't a scripted run).
    public var enabled = false
    /// Reminders authorization, once known.
    public var access: Access?
    /// A pass is running.
    public var syncing = false
    /// Tasks paired with a reminder.
    public var linked = 0
    /// The title of the list new reminders go to.
    public var list: String?
    /// When the last pass finished.
    public var lastSync: Date?
    /// The first problem of the last pass.
    public var error: String?
    /// Reminder lists, writable first.
    public var lists: [ReminderList] = []
    /// The id of the list new reminders go to.
    public var defaultList: String?
    /// Block id → the list its reminder is in (or was planned into).
    public var taskLists: [String: String] = [:]
    /// The reminders paired with a task (their identifiers).
    public var linkedReminders: Set<String> = []
    /// Counts changes to Reminders and Calendar (made anywhere), so views
    /// showing them know to read them again.
    public var storeChanges = 0

    public init() {}

    /// The lists a task can go to.
    public var writableLists: [ReminderList] { lists.filter(\.writable) }

    /// The list a task's reminder is in (or goes to): its own, else the default.
    public func list(forBlockID id: String?) -> String? {
        id.flatMap { taskLists[$0] } ?? defaultList
    }
}

/// The sync engine for the whole app. Create one at launch; every method
/// can be called from any thread and returns at once.
public final class SyncEngine: Sendable {
    /// The list made the first time a vault is synced.
    public static let listTitle = SyncPass.listTitle

    /// The loop's timing (tests shorten it).
    public struct Timing: Sendable {
        /// Quiet time that ends a burst of messages.
        public var settle: TimeInterval
        /// The safety-net wake-up.
        public var wake: TimeInterval

        public init(settle: TimeInterval = 0.3, wake: TimeInterval = 30) {
            self.settle = settle
            self.wake = wake
        }
    }

    private let core: Core

    /// The engine on the real Reminders and Calendar. With `disabled`
    /// (scripted and test runs, `SupportFolder.ephemeral` by default) it
    /// never touches Reminders, Calendar or the store on disk.
    public convenience init(
        disabled: Bool = SupportFolder.ephemeral, onUpdate: @escaping @MainActor @Sendable (SyncState) -> Void
    ) {
        let bridge = EventKitBridge()
        self.init(backend: bridge, storeDirectory: SyncStore.defaultDirectory, disabled: disabled, onUpdate: onUpdate)
        let core = self.core
        bridge.setOnChange {
            core.update { $0.storeChanges &+= 1 }
            core.mailbox.send(.poke)
        }
    }

    /// An engine on any backend. `storeDirectory` is where the links are
    /// kept (`nil`: in memory).
    public init(
        backend: any RemindersBackend, storeDirectory: URL?, disabled: Bool = SupportFolder.ephemeral,
        timing: Timing = Timing(), onUpdate: @escaping @MainActor @Sendable (SyncState) -> Void
    ) {
        core = Core(
            backend: backend, storeDirectory: storeDirectory, disabled: disabled, timing: timing, onUpdate: onUpdate)
        let thread = Thread { [core] in core.run() }
        thread.name = "konijn-reminders"
        thread.qualityOfService = .utility
        thread.start()
    }

    deinit {
        core.mailbox.close()
    }

    /// Stop the loop (also when the engine is released).
    public func stop() {
        core.mailbox.close()
    }

    /// The open vault and whether the sync is on (Settings ▸ Tasks).
    public func configure(vault: URL?, enabled: Bool) {
        core.mailbox.send(.configure(vault: vault, enabled: enabled && !core.disabled))
    }

    /// Something may have changed: run a pass soon.
    public func poke() {
        core.mailbox.send(.poke)
    }

    /// Ask for Reminders access again (Settings, the planner's "Allow…").
    public func requestAccess() {
        guard !core.disabled else { return }
        core.mailbox.send(.requestAccess)
    }

    /// Put the task's reminder in `list` (creating it there, or moving it).
    /// Shows in `state.taskLists` right away; the next pass makes it so.
    public func setTaskList(blockID: String, list: String) {
        guard !core.disabled else { return }
        core.update { $0.taskLists[blockID] = list }
        core.mailbox.send(.setList(blockID: blockID, list: list))
    }

    /// New reminders go to `list` from now on, and the ones in the old
    /// default list move there (unless planned into a list of their own).
    /// Shows in `state` right away; the next pass makes it so.
    public func setDefaultList(_ list: String) {
        guard !core.disabled else { return }
        core.update { s in
            if let title = s.lists.first(where: { $0.id == list })?.title { s.list = title }
            s.defaultList = list
        }
        core.mailbox.send(.setDefaultList(list))
    }

    /// The current state.
    public var state: SyncState {
        core.shared.withLock { $0 }
    }

    /// Calendar events for the planner: overlapping `from…to` (local days),
    /// sorted by start. Asks for Calendar access first if `askAccess` and it
    /// was never asked; empty without full access or when disabled.
    public func calendarEvents(from: LocalDate, to: LocalDate, askAccess: Bool) async -> [CalendarEvent] {
        guard !core.disabled else { return [] }
        let backend = core.backend
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var access = backend.calendarAccess()
                if access == .notDetermined && askAccess {
                    access = backend.requestCalendarAccess()
                }
                let events = access == .full ? ((try? backend.events(from: from, to: to)) ?? []) : []
                continuation.resume(returning: events)
            }
        }
    }

    /// Reminders that weren't made from notes, for the planner (see
    /// `RemindersBackend.dueReminders`), and every list. Asks for Reminders
    /// access first if `askAccess` and it was never asked; `nil` without
    /// full access, on failure or when disabled.
    public func otherReminders(from: LocalDate, to: LocalDate, askAccess: Bool) async -> OtherReminders? {
        guard !core.disabled else { return nil }
        let backend = core.backend
        let linked = state.linkedReminders
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var access = backend.remindersAccess()
                if access == .notDetermined && askAccess {
                    access = backend.requestRemindersAccess()
                }
                guard access == .full, let due = try? backend.dueReminders(from: from, to: to),
                      let lists = try? backend.lists()
                else {
                    continuation.resume(returning: nil)
                    return
                }
                let other = due.filter { !OtherReminders.isFromNote($0, linked: linked) }
                continuation.resume(returning: OtherReminders(reminders: other, lists: lists))
            }
        }
    }

    /// Change a reminder that wasn't made from a note (the planner: done,
    /// another day). Reminders paired with a task are refused: their note
    /// is where they change.
    public func updateOtherReminder(_ identifier: String, _ patch: ReminderPatch) async -> Result<ReminderData, SyncError> {
        guard !core.disabled else { return .failure(SyncError("Reminders can't be changed in a scripted run")) }
        guard !state.linkedReminders.contains(identifier) else {
            return .failure(SyncError("This reminder belongs to a task in a note"))
        }
        let backend = core.backend
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let current = try backend.get([ReminderKey(identifier: identifier)]).first ?? nil
                    if let current, OtherReminders.isFromNote(current, linked: []) {
                        continuation.resume(returning: .failure(SyncError("This reminder belongs to a task in a note")))
                        return
                    }
                    continuation.resume(returning: .success(try backend.update(identifier, patch)))
                } catch let error as SyncError {
                    continuation.resume(returning: .failure(error))
                } catch {
                    continuation.resume(returning: .failure(SyncError("\(error)")))
                }
            }
        }
    }
}

enum EngineMessage: Sendable {
    case configure(vault: URL?, enabled: Bool)
    case poke
    case requestAccess
    case setList(blockID: String, list: String)
    case setDefaultList(String)
}

/// A queue of messages with a timed wait (Rust `mpsc::recv_timeout`).
final class Mailbox<Message: Sendable>: @unchecked Sendable {
    enum Received {
        case message(Message)
        case timeout
        case closed
    }

    private let condition = NSCondition()
    private var queue: [Message] = []
    private var closed = false

    func send(_ message: Message) {
        condition.lock()
        if !closed {
            queue.append(message)
            condition.signal()
        }
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    func receive(timeout: TimeInterval) -> Received {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while queue.isEmpty {
            if closed { return .closed }
            if !condition.wait(until: deadline) {
                if queue.isEmpty { return closed ? .closed : .timeout }
                break
            }
        }
        return .message(queue.removeFirst())
    }
}

/// What the sync thread and the handle share.
final class Core: Sendable {
    let mailbox = Mailbox<EngineMessage>()
    let shared = Mutex(SyncState())
    let publishing = Mutex(false)
    let backend: any RemindersBackend
    let storeDirectory: URL?
    let disabled: Bool
    let timing: SyncEngine.Timing
    let onUpdate: @MainActor @Sendable (SyncState) -> Void

    init(
        backend: any RemindersBackend, storeDirectory: URL?, disabled: Bool, timing: SyncEngine.Timing,
        onUpdate: @escaping @MainActor @Sendable (SyncState) -> Void
    ) {
        self.backend = backend
        self.storeDirectory = storeDirectory
        self.disabled = disabled
        self.timing = timing
        self.onUpdate = onUpdate
    }

    /// Change the state; publish it if it changed.
    func update(_ change: (inout SyncState) -> Void) {
        let changed = shared.withLock { s -> Bool in
            let before = s
            change(&s)
            return s != before
        }
        if changed { publish() }
    }

    /// Call `onUpdate` on the main actor with the latest state (one call
    /// for any number of changes in between).
    private func publish() {
        let schedule = publishing.withLock { pending -> Bool in
            if pending { return false }
            pending = true
            return true
        }
        guard schedule else { return }
        Task { @MainActor [self] in
            publishing.withLock { $0 = false }
            let state = shared.withLock { $0 }
            onUpdate(state)
        }
    }

    /// The sync thread.
    func run() {
        var vault: URL?
        var enabled = false
        var store: SyncStore?
        var loadedRoot: String?
        var index = TaskIndex()
        var asked = false
        var wake = timing.wake
        var choices: [(String, String)] = []
        var defaultList: String?
        while true {
            var ask = false
            func handle(_ message: EngineMessage) {
                switch message {
                case .configure(let v, let e):
                    vault = v
                    enabled = e
                case .poke: break
                case .requestAccess: ask = true
                case .setList(let id, let list): choices.append((id, list))
                case .setDefaultList(let list): defaultList = list
                }
            }
            switch mailbox.receive(timeout: wake) {
            case .message(let m): handle(m)
            case .timeout: break
            case .closed: return
            }
            // Let a burst (a save, our own writes echoing back) settle.
            settle: while true {
                switch mailbox.receive(timeout: timing.settle) {
                case .message(let m): handle(m)
                case .timeout: break settle
                case .closed: return
                }
            }
            wake = timing.wake
            update { $0.enabled = enabled }
            guard enabled, let root = vault else { continue }

            var access = backend.remindersAccess()
            if access == .notDetermined && (!asked || ask) {
                asked = true
                access = backend.requestRemindersAccess()
            }
            update { $0.access = access }
            guard access == .full else { continue }

            let rootKey = pathKey(root)
            if store == nil || loadedRoot != rootKey {
                store = SyncStore.load(in: storeDirectory, vault: root)
                loadedRoot = rootKey
                index = TaskIndex()
            }
            guard var current = store else { continue }
            if let list = defaultList {
                current.setDefaultList(list)
                defaultList = nil
            }
            for (id, list) in choices {
                current.listChoices[id] = list
            }
            choices.removeAll()
            update { $0.syncing = true }
            let now = Date()
            let result: Result<PassReport, SyncError>
            do {
                let report = try SyncPass.run(
                    api: backend, root: root, store: &current, index: &index,
                    now: Int64(now.timeIntervalSince1970.rounded(.down)),
                    today: LocalDate(now, calendar: KonijnTasks.calendar))
                result = .success(report)
            } catch {
                result = .failure(SyncError(describe(error)))
            }
            store = current
            switch result {
            case .success(let report):
                if let secs = report.wakeIn {
                    wake = TimeInterval(min(max(secs, 1), 30))
                }
                for err in report.errors { logError(err) }
                var taskLists: [String: String] = [:]
                for (id, link) in current.links { taskLists[id] = link.list }
                for (id, list) in current.listChoices { taskLists[id] = list }
                update { s in
                    s.syncing = false
                    s.linked = report.linked
                    s.list = report.listTitle
                    s.lastSync = now
                    s.error = report.errors.first
                    s.lists = report.lists
                    s.defaultList = report.defaultList
                    s.taskLists = taskLists
                    s.linkedReminders = Set(current.links.values.map(\.reminder))
                }
            case .failure(let err):
                logError(err.message)
                update { s in
                    s.syncing = false
                    s.error = err.message
                }
            }
        }
    }
}
