// Blocks run by the real engine on a small vault (src/dataview/tests.rs).

import Foundation
import KonijnMarkdown
import Testing
@testable import KonijnDataview

@Test func rendersTheDayBlocksView() async throws {
    let root = sample("day")
    defer { removeVault(root) }
    let out = await js(root, "daily/2026-11-14/2026-11-14.md", "await dv.view(\"scripts/views/day-blocks\")")
    guard out.nodes.count == 1, case .table(let headers, let rows) = out.nodes[0] else {
        Issue.record("\(out)")
        return
    }
    #expect(headers.map(md) == ["Блок", "Теги"])
    try #require(rows.count == 2)
    let first = rows[0][0]
    #expect(first[0].md == "[[daily/2026-11-14/Call the bank.md|Call the bank]]")
    #expect(first[1].quiet && first[1].line, "\(first)")
    #expect(first[1].md == "9 lines")
    #expect(md(rows[0][1]) == "#money #job #job/contoso")
}

@Test func queriesLikeDataview() async throws {
    let root = sample("query")
    defer { removeVault(root) }
    let note = "daily/2026-11-14/2026-11-14.md"

    var out = await query(root, note, "TABLE WITHOUT ID file.link AS \"Почитать\", added AS \"Лежит с\"\nFROM \"reading\"\nWHERE !read\nSORT added ASC\nLIMIT 5")
    guard case .table(let headers, let rows)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(headers.map(md) == ["Почитать", "Лежит с"])
    try #require(rows.count == 1)
    #expect(md(rows[0][0]) == "[[reading/Book.md|Book]]")
    #expect(md(rows[0][1]) == shortDate(15, "Oct", 2026))

    out = await query(root, note, "TABLE WITHOUT ID file.link AS \"Документ\", file.folder AS \"Где\"\nWHERE active\nSORT file.mtime DESC")
    guard case .table(_, let rows)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(md(rows[0][0]) == "[[Project.md|Project]]")
    #expect(md(rows[0][1]) == "")

    out = await query(root, note, "LIST FROM #idea")
    guard case .list(let items, _)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(md(items[0].text) == "[[daily/2026-11-14/Notes.md|Notes]]")

    out = await query(root, note, "TABLE rating, length(file.tasks) AS Tasks FROM \"daily\" WHERE file.folder = this.file.folder AND file.name != this.file.name SORT file.name")
    guard case .table(let headers2, let rows2)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(headers2.map(md) == ["File", "rating", "Tasks"])
    #expect(rows2.map { md($0[2]) } == ["3", "0"])
    #expect(md(rows2[1][1]) == "9")

    out = await query(root, note, "TASK FROM \"daily\" WHERE !completed")
    guard case .tasks(let groups)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    try #require(groups.count == 1)
    // The open sub task isn't under its (done) parent: the parent isn't listed, so it's a root.
    #expect(groups[0].items.map(\.text) == ["Call [[Bank]] ⏳ 2026-11-14", "Sub task"])
    #expect(groups[0].items[0].raw == "- [ ] Call [[Bank]] ⏳ 2026-11-14 ^k3x9qa")
    #expect(groups[0].items[0].line == 6)
    #expect(groups[0].items[0].path == "daily/2026-11-14/Call the bank.md")
    #expect(groups[0].items[0].status == " ")
    #expect(groups[0].title.map(md) == "[[daily/2026-11-14/Call the bank.md|Call the bank]]")

    out = await query(root, note, "LIST length(rows) FROM \"reading\" GROUP BY read")
    guard case .list(let grouped, _)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(grouped.map { md($0.text) } == ["false: 1", "true: 1"])

    out = await query(root, note, "LIST FROM \"reading\" GROUP BY read")
    guard case .list(let byRead, _)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(md(byRead[1].children[0].text) == "[[reading/Old.md|Old]]")

    out = await query(root, note, "TABLE WITHOUT ID t AS Tag FROM \"daily\" FLATTEN file.etags AS t SORT t DESC")
    guard case .table(_, let tagRows)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(tagRows.map { md($0[0]) } == ["#money", "#job/contoso", "#idea"])

    out = await query(root, note, "LIST added FROM \"reading\" SORT added DESC")
    guard case .list(let added, _)? = out.nodes.first, out.nodes.count == 1 else {
        Issue.record("\(out)")
        return
    }
    #expect(md(added[0].text) == "[[reading/Book.md|Book]]: \(shortDate(15, "Oct", 2026))")

    out = await query(root, note, "TABLE WHERE file.name = \"Nothing\"")
    #expect(out.nodes == [.empty(what: "table")])

    out = await query(root, note, "TABLE x FROM WHERE")
    guard out.nodes.count == 1, case .error = out.nodes[0] else {
        Issue.record("\(out)")
        return
    }
}

@Test func runsDataviewJS() async throws {
    let root = sample("js")
    defer { removeVault(root) }
    let note = "daily/2026-11-14/Call the bank.md"
    let out = await js(root, note, ##"""
        const p = dv.current();
        dv.header(2, p.file.name);
        dv.paragraph(`mood ${p.mood}, tasks ${p.file.tasks.length}, done ${p.file.tasks.where(t => t.completed).length}`);
        dv.paragraph(`inlinks ${p.file.inlinks.map(l => l.fileName()).join()}`);
        dv.paragraph(`tags ${dv.pages("#job").file.name.join()}`);
        const d = dv.date("2026-11-14").plus({ days: 3 });
        dv.span(d.toFormat("yyyy-MM-dd EEE") + " " + d.weekday + " " + dv.luxon.Duration.fromObject({ hours: 36 }).as("days"));
        dv.span(` ${dv.pages('"reading"').sort(p => p.added, "desc").map(p => p.file.name).join("|")}`);
        dv.list(dv.pages('"reading"').file.link);
        dv.taskList(p.file.tasks.where(t => !t.completed), false);
        await new Promise(r => setTimeout(r, 20));
        dv.paragraph(moment("2026-11-14", "YYYY-MM-DD").add(1, "day").format("D MMMM YYYY dddd"));
        """##)
    let texts = paragraphs(out)
    try #require(texts.count == 8, "\(out)")
    #expect(texts[0] == "Call the bank")
    #expect(texts[1] == "mood fine, tasks 3, done 1")
    #expect(texts[2] == "inlinks Notes")
    #expect(texts[3] == "tags Call the bank")
    #expect(texts[4] == "2026-11-17 Tue 2 1.5 Book|Old")
    if case .list(let items, _) = out.nodes[5] {
        #expect(items.count == 2)
    } else {
        Issue.record("\(out.nodes[5])")
    }
    if case .tasks(let groups) = out.nodes[6] {
        #expect(groups[0].items.count == 2)
        #expect(groups[0].title == nil)
    } else {
        Issue.record("\(out.nodes[6])")
    }
    #expect(texts[7] == "15 November 2026 Sunday")
}

@Test func errorsShowInTheBlock() async {
    let root = sample("errors")
    defer { removeVault(root) }
    let note = "Bank.md"
    var out = await js(root, note, "dv.paragraph('before');\nconst x = 1;\nmissing.call();")
    var texts = paragraphs(out)
    #expect(texts == ["before", "ERROR ReferenceError: Can't find variable: missing (line 3)"])
    out = await js(root, note, "await dv.view('scripts/bad')")
    #expect(paragraphs(out) == ["ERROR TypeError: null is not an object (evaluating 'null.x') (scripts/bad.js, line 2)"])
    out = await js(root, note, "await dv.view('nope')")
    #expect(paragraphs(out).first?.contains("custom view not found for 'nope.js' or 'nope/view.js'") == true, "\(out)")
    out = await js(root, note, "this is not javascript")
    texts = paragraphs(out)
    #expect(texts.first?.hasPrefix("ERROR SyntaxError") == true, "\(out)")
}

@Test func runawayCodeIsStoppedAndTheContextKeepsWorking() async {
    let root = sample("runaway")
    defer { removeVault(root) }
    let note = "Bank.md"
    // One engine for both blocks, as in the Rust test (which shares a context).
    let runner = EngineRunner(root: root)
    let started = ContinuousClock.now
    var out = await runner.run(note, .js, "while (true) {}")
    #expect(paragraphs(out) == ["ERROR Stopped: the code ran for more than 1 seconds"], "\(out)")
    #expect(ContinuousClock.now - started < .seconds(3 * timeScale))
    // The context still works after that.
    out = await runner.run(note, .js, "dv.paragraph(dv.current().file.name)")
    #expect(paragraphs(out) == ["Bank"])
    // Also when the runaway code is in a view.
    try? Data("while (true) {}\n".utf8).write(to: root.appending(path: "scripts/loop.js"))
    out = await runner.run(note, .js, "dv.paragraph('a'); await dv.view('scripts/loop')")
    #expect(paragraphs(out) == ["ERROR Stopped: the code ran for more than 1 seconds"], "\(out)")
    out = await runner.run(note, .js, "dv.paragraph('again')")
    #expect(paragraphs(out) == ["again"])
}

@Test func blocksThatWaitTooLongShowWhatTheyDrew() async {
    let root = sample("late")
    defer { removeVault(root) }
    let limits = Dataview.Limits(timeLimit: 1, deadline: .milliseconds(1500))
    var out = await js(root, "Bank.md", "dv.paragraph('so far'); await new Promise(() => {}); dv.paragraph('never')", limits: limits)
    #expect(paragraphs(out) == ["so far", "ERROR The block didn’t finish within 1 seconds"])
    // A block that keeps setting 0 ms timers still meets its deadline (the
    // Rust loop would keep firing them).
    out = await js(root, "Bank.md", "dv.paragraph('x'); (function f() { setTimeout(f, 0); })(); await new Promise(() => {})", limits: limits)
    #expect(paragraphs(out) == ["x", "ERROR The block didn’t finish within 1 seconds"])
}

@Test func timersAndIntervals() async {
    let root = sample("timers")
    defer { removeVault(root) }
    let out = await js(root, "Bank.md", """
        let n = 0;
        const order = [];
        setTimeout(() => order.push('b'), 30);
        setTimeout(() => order.push('a'), 10);
        const cleared = setTimeout(() => order.push('never'), 5);
        clearTimeout(cleared);
        await new Promise(r => { const id = setInterval(() => { if (++n === 3) { clearInterval(id); r(); } }, 5); });
        await new Promise(r => setTimeout(r, 40));
        dv.paragraph(`${n} ${order.join('')}`);
        """)
    #expect(paragraphs(out) == ["3 ab"])
}

@Test func noVaultAndEmptyBlocks() async {
    // A run before any vault: the engine says so.
    let box = Answers()
    let engine = Engine(limits: .testing) { id, output in box.add(id, output) }
    engine.send(.vault(root: nil, locale: "en-US"))
    engine.send(.run(Engine.Job(id: 7, path: "x.md", language: .js, source: "dv.paragraph(1)")))
    let answers = await box.wait(count: 1)
    #expect(answers.first?.0 == 7)
    #expect(answers.first?.1 == .error("No vault is open"))

    let root = sample("empty")
    defer { removeVault(root) }
    // Nothing drawn, and an empty list/task list.
    #expect(await js(root, "Bank.md", "").nodes == [])
    #expect(await js(root, "Bank.md", "dv.list([]); dv.taskList([]); dv.table(['a'], [])").nodes == [
        .empty(what: "list"), .empty(what: "task"), .empty(what: "table"),
    ])
    #expect(await query(root, "Bank.md", "LIST FROM \"nowhere\"").nodes == [.empty(what: "list")])
    #expect(await query(root, "Bank.md", "TASK FROM \"reading\"").nodes == [.empty(what: "task")])
}

@Test func renderingRichText() async throws {
    let root = sample("rich")
    defer { removeVault(root) }
    let out = await js(root, "Bank.md", #"""
        dv.paragraph("a <b>bold</b> <i>it</i> <code>c</code> <mark>m</mark> <s>s</s> <a href='https://x.y'>link</a>");
        dv.paragraph("one<br>two <span class='muted'>quiet</span>");
        dv.table(["k", "v"], [[null, dv.date("2025-03-04T10:30")], [[1, 2], { a: 1 }]]);
        dv.list([1, [2, 3], 4]);
        dv.header(9, "big");
        dv.execute("TABLE nope FROM");
        """#)
    try #require(out.nodes.count == 6, "\(out)")
    guard case .paragraph(let p) = out.nodes[0] else { return }
    #expect(p.contains(Dataview.Part(md: "bold", bold: true)))
    #expect(p.contains(Dataview.Part(md: "it", italic: true)))
    #expect(p.contains(Dataview.Part(md: "c", code: true)))
    #expect(p.contains(Dataview.Part(md: "m", mark: true)))
    #expect(p.contains(Dataview.Part(md: "s", strike: true)))
    #expect(p.contains(Dataview.Part(md: "[link](https://x.y)")))
    guard case .paragraph(let q) = out.nodes[1] else { return }
    #expect(q.visualLines.map { $0.map(\.md).joined() } == ["one", "two quiet"])
    #expect(q.last == Dataview.Part(md: "quiet", quiet: true))
    guard case .table(_, let rows) = out.nodes[2] else { return }
    #expect(rows[0][0] == [Dataview.Part(md: "\\-", quiet: true)])
    #expect(md(rows[0][1]) == shortDate(4, "Mar", 2025) + ", 10:30")
    #expect(rows[1][0].visualLines.count == 2)
    #expect(rows[1][1] == [Dataview.Part(md: "a: ", bold: true), Dataview.Part(md: "1")])
    guard case .list(let items, let ordered) = out.nodes[3] else { return }
    #expect(!ordered)
    #expect(items.map { md($0.text) } == ["1", "4"])
    #expect(items[0].children.map { md($0.text) } == ["2", "3"])
    guard case .header(let level, let text) = out.nodes[4] else { return }
    #expect(level == 6 && md(text) == "big")
    guard case .error(let message) = out.nodes[5] else { return }
    #expect(message.hasPrefix("Dataview: "), "\(message)")
}

@Test func calendarQueriesAreRefused() async {
    let root = sample("calendar")
    defer { removeVault(root) }
    let out = await query(root, "Bank.md", "CALENDAR file.ctime")
    #expect(paragraphs(out) == ["ERROR Dataview: CALENDAR queries aren't supported in Konijn"])
}

@Test func appShimReadsButDoesNotWrite() async {
    let root = sample("app")
    defer { removeVault(root) }
    let out = await js(root, "daily/2026-11-14/Notes.md", """
        const f = app.workspace.getActiveFile();
        dv.paragraph(f.path + " " + f.basename + " " + f.extension);
        dv.paragraph(String(await app.vault.adapter.exists("reading")) + " " + String(await app.vault.adapter.exists("nope.md")));
        dv.paragraph(app.metadataCache.getFileCache(f).headings.map(h => h.heading).join());
        dv.paragraph(app.vault.getAbstractFileByPath("reading").children.map(c => c.name).join());
        dv.paragraph(app.metadataCache.getFirstLinkpathDest("Bank", f.path).path);
        dv.paragraph((await dv.io.load("Project")).split("\\n")[1]);
        try { await app.vault.modify(f, "x"); } catch (e) { dv.paragraph(e.message); }
        """)
    #expect(paragraphs(out) == [
        "daily/2026-11-14/Notes.md Notes md",
        "true false",
        "Idea",
        "Book.md,Old.md",
        "Bank.md",
        "active: true",
        "Dataview blocks in Konijn only read the vault",
    ])
}

@Test func readsStayInsideTheVault() async {
    let root = sample("outside")
    defer { removeVault(root) }
    let out = await js(root, "Bank.md", """
        for (const p of ["../outside.md", "./Bank.md", "/Project.md", "reading", ""]) {
          try { dv.paragraph(p + " " + JSON.stringify(await dv.io.load(p))); } catch (e) { dv.paragraph(p + " " + e.message); }
        }
        """)
    #expect(paragraphs(out) == [
        "../outside.md Can't read ../outside.md",
        "./Bank.md Can't read ./Bank.md",
        "/Project.md \"---\\nactive: true\\n---\\n\"",
        "reading Can't read reading",
        " Can't read ",
    ])
}

@Test func pageFieldsFromTheIndex() async {
    let root = makeVault("fields", [
        ("Note.md", "---\naliases: [One, Two]\nRating: 7\nwhen: 2026-01-02\n---\n# Head\n- [ ] Task [owner:: me] #t/x 🔼 📅 2026-11-20 ^b1\n  more text\n- item (k:: v)\n\nRead:: [[Other]]\n"),
        ("Other.md", "[[Note]] and [[Note#Head]]\n"),
        ("2026-03-04.md", "day note\n"),
        ("pic.png", "png"),
    ])
    defer { removeVault(root) }
    let out = await js(root, "Note.md", """
        const p = dv.current();
        const t = p.file.tasks[0];
        dv.paragraph([p.rating, p.Rating, p.when.toISODate(), p.file.aliases.join("|")].join(" "));
        dv.paragraph([t.text, t.due.toISODate(), t.owner, t.tags.join(), t.blockId, t.lineCount, t.section.subpath, t.link.subpath].join(" "));
        dv.paragraph([p.file.lists.length, p.file.lists[1].k, p.file.lists[1].task, p.read.path].join(" "));
        dv.paragraph([p.file.inlinks.length, dv.page("2026-03-04").file.day.toISODate(), dv.pagePaths().join()].join(" "));
        dv.paragraph(app.vault.getFiles().map(f => f.path).sort().join());
        """)
    #expect(paragraphs(out) == [
        "7 7 2026-01-02 One|Two",
        "Task [owner:: me] #t/x 🔼 📅 2026-11-20 2026-11-20 me #t/x b1 2 Head b1",
        "2 v false Other.md",
        "1 2026-03-04 2026-03-04.md, Note.md, Other.md",
        "2026-03-04.md,Note.md,Other.md,pic.png",
    ])
}

/// Every Dataview block of a real vault, run and summed up:
/// `KONIJN_DATAVIEW_VAULT=/path/to/vault swift test --filter vaultBlocks`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["KONIJN_DATAVIEW_VAULT"] != nil))
func vaultBlocks() async throws {
    let root = URL(filePath: ProcessInfo.processInfo.environment["KONIJN_DATAVIEW_VAULT"]!, directoryHint: .isDirectory)
    var notes: [URL] = []
    var stack = [root]
    while let dir = stack.popLast() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))) ?? []
        for name in names where !name.hasPrefix(".") {
            let url = dir.appending(path: name)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir)
            if isDir.boolValue {
                stack.append(url)
            } else if url.pathExtension == "md" {
                notes.append(url)
            }
        }
    }
    notes.sort { $0.path < $1.path }
    let runner = EngineRunner(root: root, limits: .standard)
    let rootPath = root.path(percentEncoded: false)
    for note in notes {
        let text = (try? String(contentsOf: note, encoding: .utf8)) ?? ""
        let u = Array(text.utf16)
        let doc = Markdown.parse(utf16: u)
        for b in doc.blocks {
            guard case .code(let lang, _) = b.kind, let l = Dataview.Language(fence: lang) else { continue }
            let source = (b.lines.lowerBound + 1..<max(b.lines.lowerBound + 1, b.lines.upperBound - 1))
                .map { String(decoding: u[doc.lines[$0].range], as: UTF16.self) }
                .joined(separator: "\n")
            var rel = note.path(percentEncoded: false)
            rel.removeFirst(rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1)
            let started = ContinuousClock.now
            let output = await runner.run(rel, l, source)
            let summary = output.nodes.map { n -> String in
                switch n {
                case .table(_, let rows): "table \(rows.count) rows; first: \(rows.first.map { $0.map(md).joined(separator: " | ") } ?? "")"
                case .error(let message): "ERROR \(message)"
                case .empty(let what): "empty \(what)"
                default: String("\(n)".prefix(120))
                }
            }
            let ms = Double((ContinuousClock.now - started).components.attoseconds) / 1e15 + Double((ContinuousClock.now - started).components.seconds) * 1000
            print("\(rel) [\(lang)] \(String(format: "%.1f", ms)) ms: \(summary.joined(separator: " ; "))")
        }
    }
}

// ----- helpers --------------------------------------------------------------------

/// Answers from an engine, collected.
final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(UInt64, Dataview.Output)] = []

    func add(_ id: UInt64, _ output: Dataview.Output) {
        lock.lock()
        answers.append((id, output))
        lock.unlock()
    }

    func wait(count: Int, timeout: Duration = .seconds(30)) async -> [(UInt64, Dataview.Output)] {
        let until = ContinuousClock.now + timeout
        while ContinuousClock.now < until {
            let a = lock.withLock { answers }
            if a.count >= count { return a }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { answers }
    }

    func take(_ id: UInt64, timeout: Duration = .seconds(30)) async -> Dataview.Output? {
        let until = ContinuousClock.now + timeout
        while ContinuousClock.now < until {
            let found: Dataview.Output? = lock.withLock {
                guard let i = answers.firstIndex(where: { $0.0 == id }) else { return nil }
                return answers.remove(at: i).1
            }
            if let found { return found }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

/// One engine on a vault, running blocks one after the other.
final class EngineRunner: Sendable {
    let engine: Engine
    let answers = Answers()
    private let ids = Counter()

    init(root: URL, limits: Dataview.Limits = .testing) {
        let answers = answers
        engine = Engine(limits: limits) { id, output in answers.add(id, output) }
        engine.send(.vault(root: root, locale: "en-US"))
    }

    func run(_ note: String, _ language: Dataview.Language, _ source: String) async -> Dataview.Output {
        let id = start(note, language, source)
        return await answers.take(id) ?? .error("no answer")
    }

    /// Send a block; its answer comes with this id.
    func start(_ note: String, _ language: Dataview.Language, _ source: String) -> UInt64 {
        let id = ids.next()
        engine.send(.run(Engine.Job(id: id, path: note, language: language, source: source)))
        return id
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        n += 1
        return n
    }
}

@Test func blocksOfOneNoteWithTimersDontMixThemUp() async {
    let root = sample("same-note")
    defer { removeVault(root) }
    // Two blocks of one note waiting at once: the first finishes before the
    // second's timer is due. (runtime.js would give the second block's timer
    // to the first, and drop it when the first finished.)
    let runner = EngineRunner(root: root)
    let id1 = runner.start("Bank.md", .js, "await new Promise(r => setTimeout(r, 30)); dv.paragraph('first')")
    let id2 = runner.start("Bank.md", .js, "await new Promise(r => setTimeout(r, 120)); dv.paragraph('second')")
    let id3 = runner.start("Project.md", .js, "await new Promise(r => setTimeout(r, 10)); dv.paragraph('other note')")
    #expect(await paragraphs(runner.answers.take(id1) ?? .error("none")) == ["first"])
    #expect(await paragraphs(runner.answers.take(id2) ?? .error("none")) == ["second"])
    #expect(await paragraphs(runner.answers.take(id3) ?? .error("none")) == ["other note"])
}
