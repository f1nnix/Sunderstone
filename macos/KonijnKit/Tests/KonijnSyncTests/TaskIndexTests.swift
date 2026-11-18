import Foundation
import KonijnCore
import KonijnMarkdown
import Testing

@testable import KonijnSync

// Ported from src/tasks/index.rs and src/tasks/mod.rs tests.

@Test func findsTasksOutsideCode() {
    let text =
        "# Note\n- [ ] One ⏳ 2026-11-14 ^a1\n```\n- [ ] not a task\n```\n> - [x] Quoted\n%%\n- [ ] hidden\n%%\n1. [ ] Numbered\n"
    let tasks = TaskIndex.parseTasks(url: URL(filePath: "/v/n.md"), text: text)
    #expect(tasks.map(\.line) == [1, 5, 9])
    #expect(tasks.map(\.title) == ["One", "Quoted", "Numbered"])
    #expect(tasks[0].blockID == "a1")
    #expect(TaskIndex.parseTasks(url: URL(filePath: "/v/n.md"), text: "no tasks [[here]]").isEmpty)
}

@Test func knowsChecklistNotes() throws {
    let dir = tempDir("index")
    defer { try? FileManager.default.removeItem(at: dir) }
    let list = dir.appending(path: "Packing.md")
    let plain = dir.appending(path: "Work.md")
    try Data("---\nchecklist: true\n---\n- [ ] Passport\n".utf8).write(to: list)
    try Data("- [ ] Report\n".utf8).write(to: plain)
    var index = TaskIndex()
    do { let changed = index.refresh([list, plain]); #expect(changed) }
    #expect(index.isChecklist(list))
    #expect(!index.isChecklist(plain))
    // Unmarking is a change even though the tasks stay the same.
    Thread.sleep(forTimeInterval: 0.005)
    try Data("---\nchecklist: false\n---\n- [ ] Passport\n".utf8).write(to: list)
    do { let changed = index.refreshFile(list); #expect(changed) }
    #expect(!index.isChecklist(list))
}

@Test func blockIdsAreFresh() {
    var seen = Set<String>()
    for _ in 0..<500 {
        let id = KonijnTasks.newBlockID { seen.contains($0) }
        #expect(id.count == 6)
        #expect(seen.insert(id).inserted)
    }
    #expect(KonijnTasks.blockID(fromURL: KonijnTasks.url(forBlockID: "k3x9qa")) == "k3x9qa")
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/") == nil)
    #expect(KonijnTasks.blockID(fromURL: "https://x") == nil)
}

// Branches without a Rust test.

@Test func blockIdsLookLikeObsidians() {
    for _ in 0..<200 {
        let id = KonijnTasks.newBlockID { _ in false }
        #expect(id.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) })
        #expect(id.contains { $0.isLetter })
    }
    // `taken` is respected.
    var calls = 0
    let id = KonijnTasks.newBlockID { _ in
        calls += 1
        return calls < 3
    }
    #expect(calls == 3 && id.count == 6)
}

@Test func taskLinks() {
    #expect(KonijnTasks.url(forBlockID: "k3x9qa") == "konijn://task/k3x9qa")
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/k3x9qa//") == "k3x9qa")
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/My-Task-1") == "My-Task-1")
    // Links made before the app was renamed.
    #expect(KonijnTasks.blockID(fromURL: "safire://task/k3x9qa") == "k3x9qa")
    #expect(KonijnTasks.blockID(fromURL: "larch://task/k3x9qa") == "k3x9qa")
    #expect(KonijnTasks.blockID(fromURL: "safire:/task/k3x9qa") == nil)
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/a b") == nil)
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/ёж") == nil)
    #expect(KonijnTasks.blockID(fromURL: "konijn://task/a/b") == nil)
    #expect(KonijnTasks.blockID(fromURL: "konijn://task///") == nil)
    #expect(KonijnTasks.blockID(fromURL: "KONIJN://task/abc") == nil)
    #expect(KonijnTasks.today() == LocalDate(Date(), calendar: KonijnTasks.calendar))
    #expect(KonijnTasks.calendar.identifier == .gregorian)
}

@Test func thePrefilterMatchesTheRustRegex() {
    func may(_ s: String) -> Bool { TaskIndex.mayHaveTasks(Array(s.utf16)) }
    #expect(may("- [ ] a"))
    #expect(may("text\n  * [x] a"))
    #expect(may(">> + [/] a"))
    #expect(may("12) [-] a"))
    #expect(may("3.\t[?]"))
    #expect(may("- [😀]"))
    #expect(may("- \t [ ]"))
    #expect(!may("-[ ] no space"))
    #expect(!may("- [] empty"))
    #expect(!may("- [ab] two"))
    #expect(!may("a - [ ] not at the start"))
    #expect(!may("1 [ ] no dot"))
    #expect(!may("- [ "))
    #expect(!may(""))
    #expect(!may("\n\n"))
}

@Test func titlesAreThePlainText() {
    let tasks = TaskIndex.parseTasks(
        url: URL(filePath: "/v/n.md"), text: "- [ ] Call **Bob** about [[Cars|the car]] #work ⏫ 📅 2026-11-20 ^b1\n")
    #expect(tasks.count == 1)
    #expect(tasks[0].title == "Call Bob about the car #work")
    #expect(tasks[0].day == d("2026-11-20"))
    #expect(tasks[0].task.priority == .high)
}

@Test func rangesAreUTF16OffsetsIntoTheLine() {
    let raw = "- [ ] Ёлка 🎄 ⏳ 2026-12-24 ^ny"
    let tasks = TaskIndex.parseTasks(url: URL(filePath: "/v/n.md"), text: "Ü\n\(raw)\n")
    #expect(tasks.count == 1)
    let t = tasks[0]
    #expect(t.line == 1 && t.raw == raw)
    #expect(t.task.description == 6..<13)
    #expect(String(decoding: Array(raw.utf16)[t.task.description], as: UTF16.self) == "Ёлка 🎄")
    #expect(t.title == "Ёлка 🎄")
}

@Test func frontmatterAndCommentsHaveNoTasks() {
    let text = "---\ntodo:\n- [ ] not a task\n---\n%%\n- [ ] neither\n%%\n- [ ] Yes\n"
    #expect(TaskIndex.parseTasks(url: URL(filePath: "/v/n.md"), text: text).map(\.title) == ["Yes"])
}

@Test func refreshFollowsTheDisk() throws {
    let dir = tempDir("index-refresh")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appending(path: "A.md")
    let b = dir.appending(path: "B.md")
    try Data("- [ ] A1\n".utf8).write(to: a)
    try Data("no tasks\n".utf8).write(to: b)
    var index = TaskIndex()
    do { let changed = index.refresh([a, b]); #expect(changed) }
    do { let changed = index.refresh([a, b]); #expect(!changed) }
    #expect(index.tasks.map(\.title) == ["A1"])
    #expect(index.state(b) != nil)
    // A file no longer in the list is dropped.
    do { let changed = index.refresh([a]); #expect(changed) }
    #expect(index.state(b) == nil)
    // A file gone from disk is dropped by refreshFile.
    try FileManager.default.removeItem(at: a)
    do { let changed = index.refreshFile(a); #expect(changed) }
    #expect(index.tasks.isEmpty)
    do { let changed = index.refreshFile(a); #expect(!changed) }
}

@Test func unreadableNotesAreKnown() throws {
    let dir = tempDir("index-lossy")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "Bad.md")
    try Data([0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE9, 0x0A]).write(to: url)
    var index = TaskIndex()
    do { let changed = index.refresh([url]); #expect(changed) }
    #expect(index.state(url) == .unreadable)
    #expect(index.fileTasks(url).isEmpty && index.properties(url) == nil)
    // Still unreadable after a rewrite: no change.
    Thread.sleep(forTimeInterval: 0.005)
    try Data([0x2D, 0x20, 0x5B, 0x20, 0x5D, 0x20, 0xE8, 0x0A]).write(to: url)
    do { let changed = index.refreshFile(url); #expect(!changed) }
    // Readable again: a change.
    try Data("- [ ] Fixed\n".utf8).write(to: url)
    do { let changed = index.refreshFile(url); #expect(changed) }
    #expect(index.fileTasks(url).map(\.title) == ["Fixed"])
}

@Test func byBlockIDIsInPathOrder() throws {
    let dir = tempDir("index-order")
    defer { try? FileManager.default.removeItem(at: dir) }
    // `PathBuf` order: "a/b.md" comes before "a-b.md" (component-wise).
    let nested = dir.appending(path: "a/b.md")
    let flat = dir.appending(path: "a-b.md")
    try FileManager.default.createDirectory(at: dir.appending(path: "a"), withIntermediateDirectories: true)
    try Data("- [ ] one ^x\n- [ ] two ^x\n".utf8).write(to: flat)
    try Data("- [ ] three ^x\n".utf8).write(to: nested)
    var index = TaskIndex()
    index.refresh([flat, nested])
    let items = index.byBlockID()["x"] ?? []
    #expect(items.map(\.title) == ["three", "one", "two"])
    #expect(index.task(withBlockID: "x")?.title == "three")
    #expect(index.task(withBlockID: "nope") == nil)
}

@Test func pathHelpers() {
    #expect(pathPrecedes("/v/a/b.md", "/v/a-b.md"))
    #expect(!pathPrecedes("/v/a-b.md", "/v/a/b.md"))
    #expect(pathPrecedes("/v/a", "/v/a/b"))
    #expect(!pathPrecedes("/v/a", "/v/a"))
    #expect(relativePath("/v", "/v/Sub/N.md") == "Sub/N.md")
    #expect(relativePath("/v", "/vault/N.md") == "/vault/N.md")
    #expect(relativePath("/v", "/v") == "")
    #expect(relativePath("/", "/N.md") == "N.md")
    #expect(joinPath("/v", "Sub/N.md") == "/v/Sub/N.md")
    #expect(joinPath("/v", "/abs/N.md") == "/abs/N.md")
    #expect(parentPath("/v/a") == "/v")
    #expect(parentPath("/v") == "/")
    #expect(parentPath("/") == nil)
    #expect(pathKey(URL(filePath: "/v/dir/", directoryHint: .isDirectory)) == "/v/dir")
}
