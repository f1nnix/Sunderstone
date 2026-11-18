import Foundation
import KonijnCore
import KonijnMarkdown
import Synchronization
import Testing

@testable import KonijnSync

// The background loop (Rust `sync_thread`), on the in-memory fake.

private let fast = SyncEngine.Timing(settle: 0.05, wake: 30)

/// Counts the main-actor updates.
private final class Updates: Sendable {
    let states = Mutex<[SyncState]>([])
    var count: Int { states.withLock { $0.count } }
    var last: SyncState? { states.withLock { $0.last } }
}

private func engine(_ fake: Fake, dir: URL? = nil, disabled: Bool = false, updates: Updates = Updates()) -> SyncEngine {
    SyncEngine(backend: fake, storeDirectory: dir, disabled: disabled, timing: fast) { state in
        MainActor.assertIsolated()
        updates.states.withLock { $0.append(state) }
    }
}

private func vault(_ name: String, _ text: String = "- [ ] Pay rent 📅 2026-11-30\n") -> URL {
    let root = tempDir("loop-\(name)")
    try! Data(text.utf8).write(to: root.appending(path: "A.md"))
    return root
}

@Test func theLoopSyncsAndPublishes() async throws {
    let fake = Fake()
    let root = vault("sync")
    defer { try? FileManager.default.removeItem(at: root) }
    let updates = Updates()
    let e = engine(fake, updates: updates)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.linked == 1 && !e.state.syncing })
    let s = e.state
    #expect(s.enabled && s.access == .full)
    #expect(s.list == SyncEngine.listTitle)
    #expect(s.lastSync != nil && s.error == nil)
    #expect(s.defaultList == "L1" && s.lists.map(\.id) == ["L1"])
    #expect(s.taskLists.values.first == "L1")
    #expect(fake.items.count == 1)
    // The main actor hears about it.
    #expect(await eventually { updates.last == e.state })
    // A poke runs another pass: a new task arrives.
    let note = root.appending(path: "A.md")
    let text = try String(contentsOf: note, encoding: .utf8)
    try Data((text + "- [ ] Call Bob ⏳ 2026-11-14\n").utf8).write(to: note)
    e.poke()
    #expect(await eventually { e.state.linked == 2 })
    #expect(fake.items.count == 2)
}

@Test func aDisabledEngineNeverTouchesReminders() async throws {
    let fake = Fake()
    let root = vault("disabled")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake, disabled: true)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    e.requestAccess()
    e.setTaskList(blockID: "abc123", list: "Work")
    e.setDefaultList("Work")
    e.poke()
    try await Task.sleep(for: .milliseconds(300))
    #expect(fake.calls == 0 && fake.accessRequests == 0)
    #expect(e.state.taskLists.isEmpty && e.state.defaultList == nil)
    #expect(!e.state.enabled)
    #expect(await e.calendarEvents(from: d("2026-11-13"), to: d("2026-11-14"), askAccess: true).isEmpty)
    #expect(fake.calendarRequests == 0)
    // Nothing in the note changed either.
    #expect(try String(contentsOf: root.appending(path: "A.md"), encoding: .utf8) == "- [ ] Pay rent 📅 2026-11-30\n")
}

@Test func switchedOffOrWithoutAVaultNothingRuns() async throws {
    let fake = Fake()
    let root = vault("off")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake)
    defer { e.stop() }
    e.configure(vault: root, enabled: false)
    e.configure(vault: nil, enabled: true)
    // Once the engine has taken both in (its own thread, maybe late under
    // load), nothing has asked Reminders anything.
    #expect(await eventually { e.state.enabled && e.state.access == nil })
    try await Task.sleep(for: .milliseconds(300))
    #expect(fake.calls == 0)
}

@Test func accessIsAskedForOnceThenOnRequest() async throws {
    let fake = Fake()
    fake.access = .notDetermined
    fake.accessAfterRequest = .notDetermined
    let root = vault("access")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.access == .notDetermined })
    #expect(fake.accessRequests == 1)
    e.poke()
    try await Task.sleep(for: .milliseconds(200))
    #expect(fake.accessRequests == 1)
    #expect(fake.calls == 0)
    // "Allow…": asked again, and this time it is granted.
    fake.accessAfterRequest = .full
    e.requestAccess()
    #expect(await eventually { e.state.linked == 1 })
    #expect(fake.accessRequests == 2 && e.state.access == .full)
}

@Test func deniedAccessIsReportedAndNothingSyncs() async throws {
    let fake = Fake()
    fake.access = .denied
    let root = vault("denied")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.access == .denied })
    #expect(fake.calls == 0 && fake.accessRequests == 0)
}

@Test func aFailedPassIsShown() async throws {
    let fake = Fake()
    fake.failing = ["ensureList"]
    let root = vault("failed")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.error == "ensureList failed" })
    #expect(!e.state.syncing && e.state.lastSync == nil)
}

@Test func listChoicesShowAtOnceAndAreApplied() async throws {
    let fake = Fake()
    fake.listIDs = ["Work"]
    let root = vault("choices", "- [ ] Report ⏳ 2026-11-14 ^rep001\n- [ ] Other ⏳ 2026-11-14 ^oth001\n")
    defer { try? FileManager.default.removeItem(at: root) }
    let e = engine(fake)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.linked == 2 })
    #expect(e.state.list(forBlockID: "rep001") == "L1")
    // Per task.
    e.setTaskList(blockID: "rep001", list: "Work")
    #expect(e.state.taskLists["rep001"] == "Work")
    #expect(await eventually { fake.find("Report").listID == "Work" })
    #expect(await eventually { !e.state.syncing })
    // The default list: the title shows at once, the old list's reminders move.
    e.setDefaultList("Work")
    #expect(e.state.defaultList == "Work" && e.state.list == "Work")
    #expect(await eventually { fake.find("Other").listID == "Work" })
    #expect(await eventually { e.state.list(forBlockID: "nope") == "Work" })
}

@Test func theStoreIsKeptOnDiskAndReloadedPerVault() async throws {
    let fake = Fake()
    let root = vault("store")
    let other = vault("store-other", "- [ ] Elsewhere 📅 2026-12-01\n")
    let db = tempDir("loop-db")
    defer {
        for u in [root, other, db] { try? FileManager.default.removeItem(at: u) }
    }
    let e = engine(fake, dir: db)
    defer { e.stop() }
    e.configure(vault: root, enabled: true)
    #expect(await eventually { e.state.linked == 1 })
    let file = db.appending(path: SyncStore.fileName(forVaultPath: SyncStore.canonicalPath(root)))
    #expect(await eventually { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) })
    e.configure(vault: other, enabled: true)
    #expect(await eventually { fake.items.count == 2 && e.state.linked == 1 })
    #expect(await eventually { (try? FileManager.default.contentsOfDirectory(atPath: db.path(percentEncoded: false)).count) == 2 })
}

@Test func calendarEventsAskForAccessWhenTold() async {
    let fake = Fake()
    let event = CalendarEvent(title: "Lunch", start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60), allDay: false)
    fake.eventList = [event]
    fake.calendarAccessValue = .notDetermined
    let e = engine(fake)
    defer { e.stop() }
    #expect(await e.calendarEvents(from: d("2026-11-13"), to: d("2026-11-26"), askAccess: false).isEmpty)
    #expect(fake.calendarRequests == 0)
    #expect(await e.calendarEvents(from: d("2026-11-13"), to: d("2026-11-26"), askAccess: true) == [event])
    #expect(fake.calendarRequests == 1)
    fake.calendarAccessValue = .denied
    #expect(await e.calendarEvents(from: d("2026-11-13"), to: d("2026-11-26"), askAccess: true).isEmpty)
    fake.calendarAccessValue = .full
    fake.failing = ["events"]
    #expect(await e.calendarEvents(from: d("2026-11-13"), to: d("2026-11-26"), askAccess: true).isEmpty)
}

@Test func theMailboxWaitsAndCloses() {
    let box = Mailbox<Int>()
    if case .timeout = box.receive(timeout: 0.01) {} else { Issue.record("expected a timeout") }
    box.send(1)
    box.send(2)
    if case .message(1) = box.receive(timeout: 1) {} else { Issue.record("expected 1") }
    box.close()
    // Messages sent before closing are still delivered; then it is closed.
    if case .message(2) = box.receive(timeout: 1) {} else { Issue.record("expected 2") }
    if case .closed = box.receive(timeout: 1) {} else { Issue.record("expected closed") }
    box.send(3)
    if case .closed = box.receive(timeout: 0) {} else { Issue.record("expected closed") }
}

@Test func syncStateHelpers() {
    var s = SyncState()
    s.lists = [ReminderList(id: "a", title: "A"), ReminderList(id: "b", title: "B", writable: false)]
    s.defaultList = "a"
    s.taskLists = ["t1": "b"]
    #expect(s.writableLists.map(\.id) == ["a"])
    #expect(s.list(forBlockID: "t1") == "b")
    #expect(s.list(forBlockID: "t2") == "a")
    #expect(s.list(forBlockID: nil) == "a")
}
