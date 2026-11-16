// The output cache and refresh rules (src/dataview/mod.rs) and the
// ToggleTaskIn path (src/workspace.rs, src/tasks/edit.rs).

import Foundation
import SafireMarkdown
import Testing
@testable import SafireDataview

/// A clock the tests move by hand.
@MainActor
final class FakeClock {
    var offset: Duration = .zero
    let base = ContinuousClock.now
    func now() -> ContinuousClock.Instant { base + offset }
}

@MainActor
private func service(_ clock: FakeClock, settle: Duration = .milliseconds(20)) -> DataviewService {
    DataviewService(timing: .init(settle: settle), limits: .testing, locale: "en-US", clock: { clock.now() })
}

/// Wait (polling the main actor) until `condition` holds.
@MainActor
private func eventually(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let until = ContinuousClock.now + timeout
    while ContinuousClock.now < until {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Let pending work settle for a while (to see that nothing happens).
private func pause(_ d: Duration = .milliseconds(150)) async {
    try? await Task.sleep(for: d)
}

private func write(_ root: URL, _ path: String, _ text: String) {
    let url = root.appending(path: path)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

private let countBlock = #"dv.paragraph(String(dv.pages('"items"').length))"#

@MainActor
@Test func cachesOutputsAndRunsBlocksWhenFirstShown() async throws {
    let root = makeVault("service-cache", [("Note.md", "x"), ("items/a.md", "a")])
    defer { removeVault(root) }
    let clock = FakeClock()
    let dv = service(clock)
    let note = root.appending(path: "Note.md")
    // No vault yet: nothing, and nothing runs.
    #expect(dv.output(note: note, language: .js, source: countBlock) == nil)
    #expect(dv.started == 0)
    dv.setVault(root)
    let v0 = dv.version
    #expect(dv.output(note: note, language: .js, source: countBlock) == nil)
    #expect(dv.started == 1)
    // Asking again while it runs doesn't run it again.
    _ = dv.output(note: note, language: .js, source: countBlock)
    #expect(dv.started == 1)
    #expect(await eventually { dv.output(note: note, language: .js, source: countBlock) != nil })
    #expect(dv.output(note: note, language: .js, source: countBlock) == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "1")])]))
    #expect(dv.version == v0 + 1)
    #expect(dv.started == 1)
    // Another source is another block; another language too.
    _ = dv.output(note: note, language: .query, source: "LIST FROM \"items\"")
    #expect(dv.started == 2)
    // A note outside the vault has no output.
    #expect(dv.output(note: root.deletingLastPathComponent().appending(path: "Else.md"), language: .js, source: countBlock) == nil)
    #expect(dv.started == 2)
}

@MainActor
@Test func notifiesWhenAnOutputChanges() async throws {
    let root = makeVault("service-notify", [("Note.md", "x"), ("items/a.md", "a")])
    defer { removeVault(root) }
    let dv = service(FakeClock())
    dv.setVault(root)
    let note = root.appending(path: "Note.md")
    var paths: [String?] = []
    let token = NotificationCenter.default.addObserver(forName: DataviewService.outputDidChange, object: dv, queue: nil) { n in
        let path = n.userInfo?["path"] as? String
        MainActor.assumeIsolated { paths.append(path) }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    let first = await dv.freshOutput(note: note, language: .js, source: countBlock)
    #expect(first == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "1")])]))
    #expect(paths == ["Note.md"])
    // The vault changes but the output doesn't: no notification, same version.
    let v = dv.version
    write(root, "Other.md", "o")
    dv.vaultChanged()
    #expect(await eventually { dv.started == 2 })
    #expect(await dv.freshOutput(note: note, language: .js, source: countBlock) == first)
    #expect(dv.version == v)
    #expect(paths == ["Note.md"])
    // It does change: a notification and a new version.
    write(root, "items/b.md", "b")
    dv.vaultChanged()
    #expect(await eventually { dv.output(note: note, language: .js, source: countBlock) != first })
    #expect(dv.output(note: note, language: .js, source: countBlock) == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "2")])]))
    #expect(dv.version == v + 1)
    #expect(paths == ["Note.md", "Note.md"])
}

@MainActor
@Test func vaultChangesRerunRecentBlocksOfTheCurrentNote() async throws {
    let root = makeVault("service-rerun", [("A.md", "a"), ("B.md", "b"), ("items/1.md", "1")])
    defer { removeVault(root) }
    let clock = FakeClock()
    let dv = service(clock)
    dv.setVault(root)
    let a = root.appending(path: "A.md")
    let b = root.appending(path: "B.md")
    _ = await dv.freshOutput(note: a, language: .js, source: countBlock)
    _ = await dv.freshOutput(note: b, language: .js, source: countBlock)
    _ = await dv.freshOutput(note: b, language: .js, source: "dv.paragraph('other')")
    #expect(dv.started == 3)
    // B was shown last: both of its blocks run again, A's doesn't.
    dv.vaultChanged()
    // A burst of changes is one re-run.
    dv.vaultChanged()
    dv.vaultChanged()
    #expect(await eventually { dv.started == 5 })
    await pause()
    #expect(dv.started == 5)
    // A's block runs when A is shown again (it is out of date).
    _ = dv.output(note: a, language: .js, source: countBlock)
    #expect(dv.started == 6)
    _ = dv.output(note: a, language: .js, source: countBlock)
    #expect(dv.started == 6)

    // Blocks not shown in the last 60 s don't run on a change …
    _ = await dv.freshOutput(note: a, language: .js, source: countBlock)
    clock.offset = .seconds(61)
    dv.vaultChanged()
    await pause()
    #expect(dv.started == 6)
    // … but are out of date, so they run when shown.
    let cached = dv.output(note: a, language: .js, source: countBlock)
    #expect(cached != nil)
    #expect(dv.started == 7)
}

@MainActor
@Test func outputsNotShownForTenMinutesAreForgotten() async throws {
    let root = makeVault("service-forget", [("A.md", "a")])
    defer { removeVault(root) }
    let clock = FakeClock()
    let dv = service(clock)
    dv.setVault(root)
    let a = root.appending(path: "A.md")
    let old = await dv.freshOutput(note: a, language: .js, source: "dv.paragraph('old')")
    #expect(old != nil)
    clock.offset = .seconds(300)
    _ = await dv.freshOutput(note: a, language: .js, source: "dv.paragraph('recent')")
    clock.offset = .seconds(601)
    // Forgetting happens when a change settles.
    dv.vaultChanged()
    await pause()
    #expect(dv.started == 2)
    #expect(dv.output(note: a, language: .js, source: "dv.paragraph('old')") == nil)
    #expect(dv.started == 3)
    // Shown 301 s ago: kept (out of date, so it runs again).
    #expect(dv.output(note: a, language: .js, source: "dv.paragraph('recent')") != nil)
    #expect(dv.started == 4)
}

@MainActor
@Test func noChangeIsScheduledWithoutOutputs() async {
    let root = makeVault("service-empty", [("A.md", "a")])
    defer { removeVault(root) }
    let dv = service(FakeClock())
    dv.setVault(root)
    dv.vaultChanged()
    await pause()
    #expect(dv.started == 0)
}

@MainActor
@Test func aSupersededResultIsDropped() async throws {
    let root = makeVault("service-superseded", [("A.md", "a"), ("data.md", "one")])
    defer { removeVault(root) }
    let dv = service(FakeClock(), settle: .milliseconds(10))
    dv.setVault(root)
    let a = root.appending(path: "A.md")
    let block = #"const t = await dv.io.load("data.md"); await new Promise(r => setTimeout(r, 400)); dv.paragraph(t)"#
    var seen: [Dataview.Output?] = []
    let token = NotificationCenter.default.addObserver(forName: DataviewService.outputDidChange, object: dv, queue: nil) { _ in
        MainActor.assumeIsolated { seen.append(dv.output(note: a, language: .js, source: block)) }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    #expect(dv.output(note: a, language: .js, source: block) == nil)
    // While the first run waits, the file changes and the block runs again.
    try await Task.sleep(for: .milliseconds(100))
    write(root, "data.md", "two")
    dv.vaultChanged()
    #expect(await eventually { dv.started == 2 })
    #expect(await eventually { !seen.isEmpty })
    await pause(.milliseconds(300))
    // Only the second run's output was taken.
    #expect(seen == [Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "two")])])])
}

@MainActor
@Test func switchingVaultsClearsOutputs() async throws {
    let one = makeVault("service-vault-1", [("A.md", "a")])
    let two = makeVault("service-vault-2", [("A.md", "a"), ("B.md", "b")])
    defer {
        removeVault(one)
        removeVault(two)
    }
    let dv = service(FakeClock())
    dv.setVault(one)
    let block = "dv.paragraph(String(dv.pages().length))"
    #expect(await dv.freshOutput(note: one.appending(path: "A.md"), language: .js, source: block) == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "1")])]))
    let v = dv.version
    // The same vault again changes nothing.
    dv.setVault(one.appending(path: "."))
    #expect(dv.version == v)
    #expect(dv.output(note: one.appending(path: "A.md"), language: .js, source: block) != nil)
    dv.setVault(two)
    #expect(dv.version == v + 1)
    #expect(dv.root == two.standardizedFileURL)
    // The old vault's notes are outside the new one.
    #expect(dv.output(note: one.appending(path: "A.md"), language: .js, source: block) == nil)
    #expect(await dv.freshOutput(note: two.appending(path: "A.md"), language: .js, source: block) == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "2")])]))
    dv.setVault(nil)
    #expect(dv.root == nil)
    #expect(dv.output(note: two.appending(path: "A.md"), language: .js, source: block) == nil)
}

@MainActor
@Test func freshOutputWaitsForTheRunUnderWay() async {
    let root = makeVault("service-fresh", [("A.md", "a")])
    defer { removeVault(root) }
    let dv = service(FakeClock())
    dv.setVault(root)
    let a = root.appending(path: "A.md")
    let block = "await new Promise(r => setTimeout(r, 50)); dv.paragraph('done')"
    #expect(dv.output(note: a, language: .js, source: block) == nil)
    let out = await dv.freshOutput(note: a, language: .js, source: block)
    #expect(out == Dataview.Output(nodes: [.paragraph(text: [Dataview.Part(md: "done")])]))
    // Up to date: returned at once, nothing runs.
    #expect(await dv.freshOutput(note: a, language: .js, source: block) == out)
    #expect(dv.started == 1)
    // Outside the vault: nil.
    #expect(await dv.freshOutput(note: URL(filePath: "/elsewhere/A.md"), language: .js, source: block) == nil)
}

// ----- toggling tasks in results ------------------------------------------------------

private func day(_ s: String) -> LocalDate { LocalDate(s)! }

@MainActor
@Test func togglesATaskFromAResult() async throws {
    let root = makeVault("service-toggle", [
        ("Note.md", "# Q\n"),
        ("Tasks.md", "# T\n- [ ] Call 📅 2026-11-20 ^c1\n- [x] Done ✅ 2026-11-13\n- [ ] Plain\n"),
    ])
    defer { removeVault(root) }
    let dv = service(FakeClock())
    dv.setVault(root)
    let note = root.appending(path: "Note.md")
    let q = "TASK FROM \"Tasks\""
    let out = await dv.freshOutput(note: note, language: .query, source: q)
    guard case .tasks(let groups)? = out?.nodes.first else {
        Issue.record("\(String(describing: out))")
        return
    }
    let items = groups[0].items
    #expect(items.map(\.status) == [" ", "x", " "])
    // Open → done, with a done date (it has Tasks fields).
    #expect(try dv.toggleTask(path: items[0].path, line: items[0].line, raw: items[0].raw, today: day("2026-11-16")))
    // Done → open, without one.
    #expect(try dv.toggleTask(path: items[1].path, line: items[1].line, raw: items[1].raw, today: day("2026-11-16")))
    // No Tasks fields: no done date.
    #expect(try dv.toggleTask(path: items[2].path, line: items[2].line, raw: items[2].raw, today: day("2026-11-16")))
    #expect(try String(contentsOf: root.appending(path: "Tasks.md"), encoding: .utf8) == "# T\n- [x] Call 📅 2026-11-20 ✅ 2026-11-16 ^c1\n- [ ] Done\n- [x] Plain\n")
    // The block runs again and shows the change.
    #expect(await eventually {
        guard case .tasks(let g)? = dv.output(note: note, language: .query, source: q)?.nodes.first else { return false }
        return g[0].items.map(\.status) == ["x", " ", "x"]
    })
    // A stale line (the task is gone): not found, nothing written.
    #expect(try !dv.toggleTask(path: "Tasks.md", line: 1, raw: "- [ ] Call 📅 2026-11-20 ^c1"))
    // Not a task, or not in the vault: nothing happens.
    #expect(try !dv.toggleTask(path: "Tasks.md", line: 0, raw: "# T"))
    #expect(try !dv.toggleTask(path: "../Tasks.md", line: 1, raw: "- [x] Call"))
}

@Test func editsByLineAndKeepsLineEndings() throws {
    let root = makeVault("toggle-crlf", [("Note.md", "# T\r\n- [ ] One ^a1\r\n- [ ] Two\r\n")])
    defer { removeVault(root) }
    let url = root.appending(path: "Note.md")
    #expect(try Dataview.toggleTask(in: url, line: 2, raw: "- [ ] Two", today: day("2026-11-13")))
    #expect(try String(contentsOf: url, encoding: .utf8) == "# T\r\n- [ ] One ^a1\r\n- [x] Two\r\n")
}

@Test func recurringCompletionInsertsTheNextAbove() throws {
    let root = makeVault("toggle-recur", [("Note.md", "- [ ] Water 🔁 every day ⏳ 2026-11-13 ^w1\n")])
    defer { removeVault(root) }
    let url = root.appending(path: "Note.md")
    #expect(try Dataview.toggleTask(in: url, line: 0, raw: "- [ ] Water 🔁 every day ⏳ 2026-11-13 ^w1", today: day("2026-11-13")))
    #expect(try String(contentsOf: url, encoding: .utf8) == "- [ ] Water 🔁 every day ⏳ 2026-11-14\n- [x] Water 🔁 every day ⏳ 2026-11-13 ✅ 2026-11-13 ^w1\n")
}

@Test func findsAMovedTaskByItsTextAndIgnoresCode() throws {
    let root = makeVault("toggle-move", [("Note.md", "```\n- [ ] X\n```\nnew line\n- [ ] X\n- [ ] Y\n- [ ] Y\n")])
    defer { removeVault(root) }
    let url = root.appending(path: "Note.md")
    // X moved from line 1 to 4; the one in code doesn't count.
    #expect(try Dataview.toggleTask(in: url, line: 1, raw: "- [ ] X", today: day("2026-11-13")))
    #expect(try String(contentsOf: url, encoding: .utf8) == "```\n- [ ] X\n```\nnew line\n- [x] X\n- [ ] Y\n- [ ] Y\n")
    // Two lines read "- [ ] Y": only the exact line will do.
    #expect(try !Dataview.toggleTask(in: url, line: 3, raw: "- [ ] Y", today: day("2026-11-13")))
    #expect(try Dataview.toggleTask(in: url, line: 6, raw: "- [ ] Y", today: day("2026-11-13")))
    #expect(try String(contentsOf: url, encoding: .utf8) == "```\n- [ ] X\n```\nnew line\n- [x] X\n- [ ] Y\n- [x] Y\n")
    #expect(Dataview.locateTask("- [ ] A\n- [ ] A\n", line: 0, raw: "- [ ] A") == 0)
    #expect(Dataview.locateTask("- [ ] A\n- [ ] A\n", line: 5, raw: "- [ ] A") == nil)
}

@Test func completingAClosedTaskChangesNothing() throws {
    let text = "- [-] Cancelled ❌ 2026-11-10\n- [x] Done\n"
    let root = makeVault("toggle-closed", [("Note.md", text)])
    defer { removeVault(root) }
    let url = root.appending(path: "Note.md")
    let before = try modificationDate(url)
    #expect(try Dataview.editTask(in: url, line: 0, raw: "- [-] Cancelled ❌ 2026-11-10", .complete(day("2026-11-13"))))
    #expect(try String(contentsOf: url, encoding: .utf8) == text)
    #expect(try modificationDate(url) == before)
    // Toggling a cancelled task reopens it, without the cancelled date.
    #expect(try Dataview.toggleTask(in: url, line: 0, raw: "- [-] Cancelled ❌ 2026-11-10", today: day("2026-11-13")))
    #expect(try String(contentsOf: url, encoding: .utf8) == "- [ ] Cancelled\n- [x] Done\n")
}

@Test func refusesNotesThatArentUTF8() throws {
    let root = makeVault("toggle-lossy", [])
    defer { removeVault(root) }
    let url = root.appending(path: "Note.md")
    try Data([0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE9, 0x0A]).write(to: url)
    #expect(throws: Dataview.TaskEditError(description: "the note isn’t valid UTF-8")) {
        try Dataview.toggleTask(in: url, line: 0, raw: "- [ ] \u{FFFD}")
    }
    #expect(throws: (any Error).self) {
        try Dataview.toggleTask(in: root.appending(path: "Missing.md"), line: 0, raw: "- [ ] x")
    }
}

private func modificationDate(_ url: URL) throws -> Date {
    try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.modificationDate] as! Date
}
