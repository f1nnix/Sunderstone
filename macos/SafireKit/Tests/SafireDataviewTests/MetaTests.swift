// Note metadata the index is built on (src/plugins/meta.rs and its tests).

import Foundation
import Testing
@testable import SafireDataview

@Test func readsHeadingsLinksAndTags() throws {
    let text = "---\ntags: [home, trip]\ntitle: x\n---\n# Title #\nText #idea and #2026 `#code` [[Other|that]] ![[pic.png]]\n```\n# not a heading [[No]]\n```\n## Sub\n[md](folder/Note%20B.md)\n"
    #expect(headings(text) == .array([
        .object([("level", .int(1)), ("text", .string("Title")), ("line", .int(4))]),
        .object([("level", .int(2)), ("text", .string("Sub")), ("line", .int(9))]),
    ]))
    #expect(tags(text) == ["home", "trip", "idea"])
    let files = [FileEntry(path: "Other.md"), FileEntry(path: "pic.png"), FileEntry(path: "folder/Note B.md")]
    let links = linksJSON(files, text, from: "Note.md")
    #expect(links[0]["path"].string == "Other.md")
    #expect(links[0]["display"].string == "that")
    #expect(links[1]["embed"].bool == true)
    #expect(links[1]["path"].string == "pic.png")
    #expect(links[2]["path"].string == "folder/Note B.md")
    #expect(links.array?.count == 3)
    #expect(propertiesJSON(text)["tags"] == .strings(["home", "trip"]))
}

@Test func resolvesLikeObsidian() {
    let files = [FileEntry(path: "a/Note.md"), FileEntry(path: "b/c/Note.md"), FileEntry(path: "Daily.md"), FileEntry(path: "daily/2026-11-13.md")]
    #expect(resolveLink(files, "Note", from: "b/c/X.md") == "b/c/Note.md")
    #expect(resolveLink(files, "Note", from: "Top.md") == "a/Note.md")
    #expect(resolveLink(files, "daily/2026-11-13", from: nil) == "daily/2026-11-13.md")
    #expect(resolveLink(files, "2026-11-13#Plan", from: nil) == "daily/2026-11-13.md")
    #expect(resolveLink(files, "Missing", from: nil) == nil)
}

@Test func resolveLinkEdgeCases() {
    let files = [
        FileEntry(path: "Daily.md"), FileEntry(path: "x/y/Deep.md"), FileEntry(path: "z/Deep.md"), FileEntry(path: "img/Pic.PNG"),
        FileEntry(path: "q/Same.md"), FileEntry(path: "r/Same.md"),
    ]
    // Case doesn't matter; `.md`, an alias, a heading and leading slashes are ignored.
    #expect(resolveLink(files, "daily", from: nil) == "Daily.md")
    #expect(resolveLink(files, "DAILY.md", from: nil) == "Daily.md")
    #expect(resolveLink(files, " /Daily|shown ", from: nil) == "Daily.md")
    #expect(resolveLink(files, "Daily#Head|alias", from: nil) == "Daily.md")
    // Empty links resolve to nothing.
    #expect(resolveLink(files, "", from: nil) == nil)
    #expect(resolveLink(files, "#Heading", from: nil) == nil)
    #expect(resolveLink(files, "|alias", from: nil) == nil)
    // The shortest path wins (fewest folders, then fewest bytes), else the first.
    #expect(resolveLink(files, "Deep", from: nil) == "z/Deep.md")
    #expect(resolveLink(files, "Same", from: nil) == "q/Same.md")
    #expect(resolveLink(files, "Same", from: "r/Other.md") == "r/Same.md")
    // A partial path must match the end of the file's path.
    #expect(resolveLink(files, "y/Deep", from: nil) == "x/y/Deep.md")
    #expect(resolveLink(files, "w/Deep", from: nil) == nil)
    // Other files by their full name (the extension is lowercased in the
    // listing, the name keeps its case).
    #expect(resolveLink(files, "pic.png", from: nil) == "img/Pic.PNG")
    #expect(resolveLink(files, "Pic", from: nil) == nil)
    #expect(files[3].ext == "png" && files[3].stem == "Pic")
}

@Test func proseLinesSkipFrontmatterAndCode() {
    let text = "---\na: 1\n...\nOne\n  ```js\ncode\n```also closes\n~~~\n```\n~~~\nTwo\r\nlast"
    #expect(proseLines(text).map { "\($0.0):\($0.1)" } == ["3:One", "10:Two", "11:last"])
    // An unclosed frontmatter swallows the note.
    #expect(proseLines("---\na: 1\nb\n").isEmpty)
    // `---` later on isn't frontmatter.
    #expect(proseLines("x\n---\ny").map(\.1) == ["x", "---", "y"])
    #expect(rustLines("a\r\nb\n\nc\r") == ["a", "b", "", "c\r"])
    #expect(rustLines("") == [])
    #expect(rustLines("\n") == [""])
}

@Test func headingEdgeCases() {
    let h = headings("#NoSpace\n####### seven\n#\ttab\n### Closed ###  \n  # indented\n#\n")
    #expect(h == .array([
        .object([("level", .int(1)), ("text", .string("tab")), ("line", .int(2))]),
        .object([("level", .int(3)), ("text", .string("Closed")), ("line", .int(3))]),
    ]))
}

@Test func linkEdgeCases() {
    let links = rawLinks("[[ A | shown ]] [[B]] ![[C|300]] [x](https://e.com/a.md) [y](z.md#h) ![i](p.md) [n](no.txt)\n[[unclosed\n")
    #expect(links.map(\.target) == ["A", "B", "C", "z.md", "p.md"])
    #expect(links.map(\.display) == ["shown", "B", "300", "y", "i"])
    #expect(links.map(\.embed) == [false, false, true, false, true])
    #expect(links.allSatisfy { $0.line == 0 })
}

@Test func tagEdgeCases() {
    // A text `tags` property is split on commas and spaces; `#` is dropped;
    // repeats (in any ASCII case) and numbers are skipped.
    #expect(tags("---\ntags: a, #b c\n---\n#A #B #d #123\n") == ["a", "b", "c", "d"])
    #expect(tags("---\ntags:\n  - x/y\n  - '#z'\n---\n") == ["x/y", "z"])
    #expect(tags("```\n#code\n```\n`#inline` #real") == ["real"])
    #expect(tags("no tags here") == [])
}

@Test func propertiesAsJSON() {
    let p = propertiesJSON("---\nn: 3\nf: 1.5\nb: yes\nd: 2026-11-14\nt: \"quoted\"\nl: [a, b]\ne:\nn: 4\nbig: inf\n---\n")
    // Keys keep their first place; a repeated key takes the last value.
    guard case .object(let o) = p.value else {
        Issue.record("\(p)")
        return
    }
    #expect(o.keys == ["n", "f", "b", "d", "t", "l", "e", "big"])
    #expect(p.text == #"{"n":4,"f":1.5,"b":true,"d":"2026-11-14","t":"quoted","l":["a","b"],"e":null,"big":null}"#)
}

@Test func jsonText() {
    let v = JSON.object([("s", .string("q\"\\\n\r\t\u{08}\u{0C}\u{01}é🎉")), ("a", .array([.int(1), .double(0.1), .double(-2), .bool(false), .null])), ("big", .double(1e21))])
    #expect(v.text == #"{"s":"q\"\\\n\r\t\b\f\u0001é🎉","a":[1,0.1,-2,false,null],"big":1e+21}"#)
    let parsed = try? JSONSerialization.jsonObject(with: Data(v.text.utf8)) as? [String: Any]
    #expect(parsed?["s"] as? String == "q\"\\\n\r\t\u{08}\u{0C}\u{01}é🎉")
}
