// The index (src/dataview/index.rs and its tests), plus the edge cases its
// branches handle.

import Foundation
import Testing
@testable import KonijnDataview

private func pairs(_ fields: [(String, String)]) -> [[String]] {
    fields.map { [$0.0, $0.1] }
}

@Test func readsInlineFields() {
    #expect(pairs(inlineFields("Rating:: 9")) == [["Rating", "9"]])
    #expect(pairs(inlineFields("- [ ] Task [due:: 2026-11-20] and (mood:: good)")) == [["due", "2026-11-20"], ["mood", "good"]])
    #expect(pairs(inlineFields("**Due Date**:: tomorrow")) == [["Due Date", "tomorrow"]])
    #expect(inlineFields("see https://example.com:: no").isEmpty)
    #expect(inlineFields("`code:: no`").isEmpty)
    #expect(inlineFields("Just text").isEmpty)
}

@Test func inlineFieldEdgeCases() {
    // A whole-line field after quote markers, a list marker and a task box.
    #expect(pairs(inlineFields("> > - [x] Owner:: me")) == [["Owner", "me"]])
    #expect(pairs(inlineFields("1. Step:: one")) == [["Step", "one"]])
    #expect(pairs(inlineFields("  * Key::   spaced  ")) == [["Key", "spaced"]])
    // An empty value is a field too.
    #expect(pairs(inlineFields("Empty::")) == [["Empty", ""]])
    #expect(pairs(inlineFields("[empty::]")) == [["empty", ""]])
    // Bracketed fields win: the line isn't also read as a whole-line field.
    #expect(pairs(inlineFields("a:: b [c:: d]")) == [["c", "d"]])
    // Markup around the key goes, inside it stays.
    #expect(pairs(inlineFields("~~=_key_=~~:: v")) == [["key", "v"]])
    #expect(pairs(inlineFields("[**snake_case**:: v]")) == [["snake_case", "v"]])
    // Implausible keys.
    #expect(inlineFields("#tag:: no").isEmpty)
    #expect(inlineFields("[#tag:: no]").isEmpty)
    #expect(inlineFields(String(repeating: "k", count: 65) + ":: v").isEmpty)
    #expect(pairs(inlineFields(String(repeating: "к", count: 64) + ":: v")) == [[String(repeating: "к", count: 64), "v"]])
    #expect(inlineFields("**:: v").isEmpty)
    // Keys can't hold brackets or parentheses; code in a key is blanked
    // before the line is read (as in Rust).
    #expect(inlineFields("a(b:: c").isEmpty)
    #expect(pairs(inlineFields("a`b`c:: d")) == [["a   c", "d"]])
    // Code is blanked one space per UTF-8 byte, so text after it reads on.
    #expect(pairs(inlineFields("[k:: a `ü` b]")) == [["k", "a" + String(repeating: " ", count: 6) + "b"]])
    #expect(stripCode("x `ü` y") == "x " + String(repeating: " ", count: 4) + " y")
    #expect(stripCode("no code") == "no code")
    #expect(stripCode("open `tick") == "open  " + String(repeating: " ", count: 4))
}

@Test func lineTagsSkipCodeAndNumbers() {
    #expect(lineTags("a #one (#two) #2026 `#code` x#no #a/b-c_d") == ["#one", "#two", "#a/b-c_d"])
    #expect(lineTags("#тег и #日本") == ["#тег", "#日本"])
    #expect(lineTags("no tags") == [])
}

@Test func recordsListsAndTasks() throws {
    let entry = FileEntry(path: "daily/2026-11-14/Block.md", size: 1, modified: 2, created: 3)
    let text = "---\ntags: [job/contoso]\nactive: true\n---\n# Plan\n- [ ] Call [[Bank]] ⏳ 2026-11-14 #money ^k3x9qa\n  - [x] Sub ✅ 2026-11-13\n- Plain\n\nmood:: fine\n"
    let r = record(entry, text, [])
    #expect(r["frontmatter"]["active"].bool == true)
    #expect(r["tags"] == .strings(["#job/contoso", "#money"]))
    #expect(r["fields"] == .array([.array([.string("mood"), .string("fine"), .int(9)])]))
    let lists = try #require(r["lists"].array)
    try #require(lists.count == 3)
    #expect(lists[0]["text"].string == "Call [[Bank]] ⏳ 2026-11-14 #money")
    #expect(lists[0]["block"].string == "k3x9qa")
    #expect(lists[0]["status"].string == " ")
    #expect(lists[0]["dates"]["scheduled"].string == "2026-11-14")
    #expect(lists[0]["section"].string == "Plan")
    #expect(lists[0]["links"][0]["target"].string == "Bank")
    #expect(lists[1]["parent"].number == 5)
    #expect(lists[1]["dates"]["completion"].string == "2026-11-13")
    #expect(lists[2]["status"].isNull)
    #expect(lists[2]["parent"].isNull)
    // The rest of the record.
    #expect(r["path"].string == "daily/2026-11-14/Block.md")
    #expect(r["ctime"].number == 3 && r["mtime"].number == 2 && r["size"].number == 1)
    #expect(r["headings"] == .array([.object([("level", .int(1)), ("text", .string("Plan")), ("line", .int(4))])]))
    #expect(r["links"][0]["path"].isNull)
    #expect(r["links"][0]["line"].number == 5)
    #expect(lists[0]["raw"].string == "- [ ] Call [[Bank]] ⏳ 2026-11-14 #money ^k3x9qa")
    #expect(lists[0]["symbol"].string == "-")
    #expect(lists[0]["level"].number == 0)
    #expect(lists[1]["level"].number == 1)
    #expect(lists[0]["tags"] == .strings(["#money"]))
    #expect(lists[0]["priority"].string == "none")
    #expect(lists[0]["recurrence"].isNull)
    #expect(lists[2]["dates"].isNull)
}

@Test func listEdgeCases() throws {
    let files = [FileEntry(path: "a/Bank.md"), FileEntry(path: "x/Bank.md")]
    let text = """
        - [ ] Water 🔁 every day ⏫ 📅 2026-11-20 [who:: me]
          continued text
          more
        - Next (k:: v) [[Bank]] ![[pic.png]]

          - indented after a blank
        Paragraph
          - after a paragraph
        1. [/] Ordered
        ```
        - [ ] in code
        ```
        %%
        - [ ] in a comment
        %%
        > - [ ] quoted
        ## Other
        * star
        """
    let items = lists(text, files, path: "x/Note.md")
    let byText = Dictionary(uniqueKeysWithValues: items.map { ($0["text"].string ?? "", $0) })
    #expect(items.map { $0["text"].string ?? "" } == [
        "Water 🔁 every day ⏫ 📅 2026-11-20 [who:: me]", "Next (k:: v) [[Bank]] ![[pic.png]]", "indented after a blank",
        "after a paragraph", "Ordered", "quoted", "star",
    ])
    let water = try #require(byText["Water 🔁 every day ⏫ 📅 2026-11-20 [who:: me]"])
    // Indented text below an item adds to its line count.
    #expect(water["lineCount"].number == 3)
    #expect(water["fields"] == .array([.strings(["who", "me"])]))
    let next = try #require(byText["Next (k:: v) [[Bank]] ![[pic.png]]"])
    #expect(next["lineCount"].number == 1)
    #expect(next["fields"] == .array([.strings(["k", "v"])]))
    // Links resolve from the note's folder first.
    #expect(next["links"][0]["path"].string == "x/Bank.md")
    #expect(next["links"][1]["embed"].bool == true)
    #expect(next["links"][1]["path"].isNull)
    // A blank line doesn't end the nesting, a paragraph at indent 0 does.
    #expect(byText["indented after a blank"]?["parent"].number == 3)
    #expect(byText["after a paragraph"]?["parent"].isNull == true)
    let ordered = try #require(byText["Ordered"])
    #expect(ordered["symbol"].string == "1.")
    #expect(ordered["status"].string == "/")
    #expect(byText["quoted"]?["status"].string == " ")
    #expect(byText["star"]?["section"].string == "Other")
    #expect(byText["star"]?["symbol"].string == "*")

    let recurring = lists("- [ ] Water 🔁 every day ⏫ 📅 2026-11-20\n", [], path: "n.md")
    #expect(recurring[0]["priority"].string == "high")
    #expect(recurring[0]["recurrence"].string == "every day")
    #expect(recurring[0]["dates"]["due"].string == "2026-11-20")
}

@Test func recordWithoutFrontmatter() {
    let text = "Text\n```\nk:: in code\n# not a heading\n```\nk:: v\n~~~\n[[No]]\n~~~\n"
    let r = record(FileEntry(path: "n.md"), text, [])
    #expect(r["frontmatter"].isNull)
    #expect(r["fields"] == .array([.array([.string("k"), .string("v"), .int(5)])]))
    #expect(r["headings"] == .array([]))
    #expect(r["links"] == .array([]))
    #expect(r["lists"] == .array([]))
    // `---` not on the first line is no frontmatter.
    #expect(record(FileEntry(path: "n.md"), "\n---\na: 1\n---\n", [])["frontmatter"].isNull)
    // CRLF frontmatter.
    #expect(record(FileEntry(path: "n.md"), "---\r\na: 1\r\n---\r\n", [])["frontmatter"]["a"].number == 1)
}

// ----- the index on disk -----------------------------------------------------------

@Test func indexRefreshesBySinceGenerations() throws {
    let root = makeVault("index-gen", [("A.md", "# A\n[[B]]\n"), ("B.md", "b"), ("pic.png", "png"), ("sub/C.md", "c"), (".hidden/H.md", "h"), ("node_modules/x.md", "x")])
    defer { removeVault(root) }
    let index = Index(root: root)
    index.refresh()
    #expect(index.generation == 1)
    #expect(index.files.map(\.path) == ["A.md", "B.md", "pic.png", "sub/C.md"])
    #expect(index.folders == ["sub"])
    var since = try parse(index.since(0))
    #expect(since["gen"] as? Int == 1)
    #expect(since["full"] as? Bool == true)
    #expect(pagePaths(since) == ["A.md", "B.md", "sub/C.md"])
    #expect((since["files"] as? [[String: Any]])?.map { $0["path"] as? String } == ["pic.png"])
    #expect(since["folders"] as? [String] == ["sub"])
    // A's link resolves against the listing.
    let a = (since["pages"] as? [[String: Any]])?.first
    #expect(((a?["links"] as? [[String: Any]])?.first?["path"]) as? String == "B.md")

    // Not dirty: nothing happens.
    index.refresh()
    #expect(index.generation == 1)
    // Dirty but unchanged: still the same generation.
    index.dirty = true
    index.refresh()
    #expect(index.generation == 1)

    // A changed note goes out alone; a removed one in `removed`.
    try write(root, "B.md", "bb changed")
    try FileManager.default.removeItem(at: root.appending(path: "sub/C.md"))
    index.dirty = true
    index.refresh()
    #expect(index.generation == 2)
    since = try parse(index.since(1))
    #expect(since["full"] as? Bool == false)
    #expect(pagePaths(since) == ["B.md"])
    #expect(since["removed"] as? [String] == ["sub/C.md"])
    // Up to date: nothing to send.
    since = try parse(index.since(2))
    #expect(pagePaths(since) == [])
    #expect(since["removed"] as? [String] == [])
    // A runtime that claims to be ahead gets everything.
    since = try parse(index.since(9))
    #expect(since["full"] as? Bool == true)
    #expect(pagePaths(since) == ["A.md", "B.md"])

    // A new non-note file changes the structure (a new generation, no pages).
    try write(root, "doc.pdf", "pdf")
    index.dirty = true
    index.refresh()
    #expect(index.generation == 3)
    since = try parse(index.since(2))
    #expect(pagePaths(since) == [])
    #expect((since["files"] as? [[String: Any]])?.count == 2)
    // A new folder too.
    try FileManager.default.createDirectory(at: root.appending(path: "empty"), withIntermediateDirectories: true)
    index.dirty = true
    index.refresh()
    #expect(index.generation == 4)
}

@Test func touchMarksTheIndexDirtyOnlyWhenTheNoteChanged() throws {
    let root = makeVault("index-touch", [("A.md", "a"), ("B.md", "b")])
    defer { removeVault(root) }
    let index = Index(root: root)
    index.refresh()
    #expect(!index.dirty)
    index.touch("A.md")
    #expect(!index.dirty)
    // A note the index doesn't know yet.
    index.touch("New.md")
    #expect(index.dirty)
    index.refresh()
    // Same size, other content and time.
    try write(root, "A.md", "z")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: root.appending(path: "A.md").path)
    index.touch("A.md")
    #expect(index.dirty)
    index.refresh()
    // A note that went away.
    try FileManager.default.removeItem(at: root.appending(path: "B.md"))
    index.touch("B.md")
    #expect(index.dirty)
}

@Test func removalLogIsTrimmed() throws {
    var files: [(String, String)] = []
    for i in 0..<4100 { files.append(("n/\(i).md", "")) }
    let root = makeVault("index-log", files)
    defer { removeVault(root) }
    let index = Index(root: root)
    index.refresh()
    #expect(index.generation == 1)
    try FileManager.default.removeItem(at: root.appending(path: "n"))
    try write(root, "keep.md", "k")
    index.dirty = true
    index.refresh()
    #expect(index.generation == 2)
    // 4100 removals at generation 2: the log was trimmed, so a runtime at 1
    // can't be told what went and gets everything.
    let since = try parse(index.since(1))
    #expect(since["full"] as? Bool == true)
    #expect(pagePaths(since) == ["keep.md"])
    #expect((since["removed"] as? [String])?.isEmpty == true)
}

@Test func readsFilesInsideTheVaultOnly() throws {
    let root = makeVault("index-read", [("A.md", "\u{FEFF}a\r\nb\r\n"), ("sub/B.txt", "b")])
    defer { removeVault(root) }
    try write(root.deletingLastPathComponent(), "konijn-outside-\(getpid()).md", "secret")
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().appending(path: "konijn-outside-\(getpid()).md")) }
    let index = Index(root: root)
    // BOM and CRLF go, as when notes are read.
    #expect(index.read("A.md") == "a\nb\n")
    #expect(index.read("/A.md") == "a\nb\n")
    #expect(index.read("sub//B.txt") == "b")
    #expect(index.read("sub/./B.txt") == "b")
    #expect(index.read("sub") == nil)
    #expect(index.read("") == nil)
    #expect(index.read("missing.md") == nil)
    #expect(index.read("../konijn-outside-\(getpid()).md") == nil)
    #expect(index.read("sub/../A.md") == nil)
    #expect(index.read("./A.md") == nil)
}

@Test func vaultPaths() {
    let root = URL(filePath: "/v", directoryHint: .isDirectory)
    #expect(vaultPath(root, "a/b.md")?.path == "/v/a/b.md")
    #expect(vaultPath(root, "///a.md")?.path == "/v/a.md")
    #expect(vaultPath(root, "a/./b")?.path == "/v/a/b")
    #expect(vaultPath(root, "a/")?.path == "/v/a")
    #expect(vaultPath(root, "") == nil)
    #expect(vaultPath(root, "/") == nil)
    #expect(vaultPath(root, ".") == nil)
    #expect(vaultPath(root, "./a") == nil)
    #expect(vaultPath(root, "a/../b") == nil)
    #expect(vaultPath(root, "..") == nil)
}

@Test func listsSymlinkedFilesButNotSymlinkedFolders() throws {
    let root = makeVault("index-links", [("real/A.md", "a")])
    defer { removeVault(root) }
    try FileManager.default.createSymbolicLink(atPath: root.appending(path: "Alias.md").path, withDestinationPath: root.appending(path: "real/A.md").path)
    try FileManager.default.createSymbolicLink(atPath: root.appending(path: "linked").path, withDestinationPath: root.appending(path: "real").path)
    try FileManager.default.createSymbolicLink(atPath: root.appending(path: "Broken.md").path, withDestinationPath: root.appending(path: "nowhere.md").path)
    let listing = listVault(root)
    #expect(listing.files.map(\.path) == ["Alias.md", "real/A.md"])
    #expect(listing.folders == ["real"])
    #expect(listing.files[0].size == 1)
}

// ----- helpers -----------------------------------------------------------------------

private func write(_ root: URL, _ path: String, _ text: String) throws {
    let url = root.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func parse(_ json: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

private func pagePaths(_ since: [String: Any]) -> [String] {
    ((since["pages"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
}
