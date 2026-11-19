// src/plugins/meta.rs and mod.rs tests, and the file helpers of host.rs.

import Foundation
import Testing
@testable import KonijnPlugins

private func file(_ path: String) -> FileEntry { FileEntry(path: path) }

@Test func readsHeadingsLinksAndTags() {
    let text = "---\ntags: [home, trip]\ntitle: x\n---\n# Title #\nText #idea and #2026 `#code` [[Other|that]] ![[pic.png]]\n```\n# not a heading [[No]]\n```\n## Sub\n[md](folder/Note%20B.md)\n"
    #expect(Meta.headings(text) == [["level": 1, "text": "Title", "line": 4], ["level": 2, "text": "Sub", "line": 9]])
    #expect(Meta.tags(text) == ["home", "trip", "idea"])
    let files = [file("Other.md"), file("pic.png"), file("folder/Note B.md")]
    let links = Meta.linksJSON(files, text, from: "Note.md")
    #expect(links[0]?["path"] == "Other.md")
    #expect(links[0]?["display"] == "that")
    #expect(links[1]?["embed"] == true)
    #expect(links[1]?["path"] == "pic.png")
    #expect(links[2]?["path"] == "folder/Note B.md")
    #expect(links.array?.count == 3)
    #expect(Meta.propertiesJSON(text)["tags"] == ["home", "trip"])
}

@Test func resolvesLikeObsidian() {
    let files = [file("a/Note.md"), file("b/c/Note.md"), file("Daily.md"), file("daily/2026-11-13.md")]
    #expect(Meta.resolveLink(files, "Note", from: "b/c/X.md") == "b/c/Note.md")
    #expect(Meta.resolveLink(files, "Note", from: "Top.md") == "a/Note.md")
    #expect(Meta.resolveLink(files, "daily/2026-11-13", from: nil) == "daily/2026-11-13.md")
    #expect(Meta.resolveLink(files, "2026-11-13#Plan", from: nil) == "daily/2026-11-13.md")
    #expect(Meta.resolveLink(files, "Missing", from: nil) == nil)
    #expect(Meta.linkTo(files, "a/Note.md") == "a/Note")
    #expect(Meta.linkTo(files, "Daily.md") == "Daily")
}

@Test func moreLinkResolution() {
    let files = [file("x/Plan.md"), file("x/y/Plan.md"), file("img/Photo.PNG"), file("Notes/Ünïcode.md"), file("img/a.png"), file("other/a.png")]
    // The fewest folders, then the shortest path.
    #expect(Meta.resolveLink(files, "Plan", from: nil) == "x/Plan.md")
    #expect(Meta.resolveLink(files, "y/Plan", from: nil) == "x/y/Plan.md")
    #expect(Meta.resolveLink(files, "/x/Plan.md|alias", from: nil) == "x/Plan.md")
    #expect(Meta.resolveLink(files, "photo.png", from: nil) == "img/Photo.PNG")
    #expect(Meta.resolveLink(files, "ünïcode", from: nil) == "Notes/Ünïcode.md")
    #expect(Meta.resolveLink(files, "  ", from: nil) == nil)
    #expect(Meta.resolveLink(files, "#heading", from: nil) == nil)
    // Non-notes: the name, or the path when the name clashes… for notes only.
    #expect(Meta.linkTo(files, "img/Photo.PNG") == "Photo.PNG")
    #expect(Meta.linkTo(files, "img/a.png") == "a.png")
    #expect(Meta.linkTo(files, "Missing.md") == "Missing")
}

@Test func proseSkipsFrontmatterAndFences() {
    let text = "---\r\ntitle: x\r\n...\r\n# One\r\n~~~\n# no\n~~~\n  ```js\n## no\n  ```\n### Three ###   \n####### seven\n#nospace\n"
    #expect(Meta.headings(text) == [["level": 1, "text": "One", "line": 3], ["level": 3, "text": "Three", "line": 10]])
    #expect(Meta.lines("a\r\nb\n\nc") == ["a", "b", "", "c"])
    #expect(Meta.lines("a\n") == ["a"])
    #expect(Meta.lines("") == [])
    #expect(Meta.lines("x\r") == ["x\r"])
}

@Test func tagsFromPropertiesAndText() {
    #expect(Meta.tags("---\ntags: a, #b c\n---\n#B #d/e-f (#g) x#no #12 #ü\n") == ["a", "b", "c", "d/e-f", "g", "ü"])
    #expect(Meta.tags("---\ntags:\n  - one\n  - Two\n---\n#two `#code` and ``#x`` #three\n") == ["one", "Two", "x", "three"])
    #expect(Meta.tags("no tags") == [])
}

@Test func linksSkipURLsAndCode() {
    let links = Meta.rawLinks("[web](https://x.md) [ok](a%20b.md#h) ![[ p.png | big ]]\n```\n[[in code]]\n```\n")
    #expect(links == [
        Meta.RawLink(target: "p.png", display: "big", line: 0, embed: true),
        Meta.RawLink(target: "a b.md", display: "ok", line: 0, embed: false),
    ])
}

@Test func metaCacheFollowsStamps() throws {
    let root = tempDir()
    write("[[B]] #x", to: root.appending(path: "A.md"))
    write("#x #y", to: root.appending(path: "B.md"))
    var cache = MetaCache()
    var files = listVault(root).files
    cache.refresh(root, files)
    #expect(cache.backlinks(files, "B.md") == ["A.md"])
    #expect(cache.allTags() == [["tag": "x", "count": 2], ["tag": "y", "count": 1]])
    try FileManager.default.removeItem(at: root.appending(path: "A.md"))
    write("[[A]]", to: root.appending(path: "C.md"))
    files = listVault(root).files
    cache.refresh(root, files)
    #expect(cache.backlinks(files, "B.md") == [])
    #expect(cache.notes.keys.sorted() == ["B.md", "C.md"])
}

@Test func yamlValues() {
    #expect(Support.yamlValue(true) == "true")
    #expect(Support.yamlValue("plain text") == "plain text")
    #expect(Support.yamlValue("a: b") == "\"a: b\"")
    #expect(Support.yamlValue("true") == "\"true\"")
    #expect(Support.yamlValue("2026") == "\"2026\"")
    #expect(Support.yamlValue(["a", "b c"]) == "[a, b c]")
    #expect(Support.yamlValue(.null) == "")
    // More of the rules.
    #expect(Support.yamlValue(3) == "3")
    #expect(Support.yamlValue(1.5) == "1.5")
    #expect(Support.yamlValue("") == "\"\"")
    #expect(Support.yamlValue("x #y") == "\"x #y\"")
    #expect(Support.yamlValue("#tag") == "\"#tag\"")
    #expect(Support.yamlValue("- item") == "\"- item\"")
    #expect(Support.yamlValue(" lead") == "\" lead\"")
    #expect(Support.yamlValue("Yes") == "\"Yes\"")
    #expect(Support.yamlValue("inf") == "\"inf\"")
    #expect(Support.yamlValue("1e5") == "\"1e5\"")
    #expect(Support.yamlValue("1.2.3") == "1.2.3")
    #expect(Support.yamlValue("2026-11-13") == "2026-11-13")
    #expect(Support.yamlValue("say \"hi\"") == "say \"hi\"")
    #expect(Support.yamlValue("'quoted'") == "\"'quoted'\"")
    #expect(Support.yamlValue(["k": 1, "a": [true]]) == #"{"a":[true],"k":1}"#)
}

@Test func decodesLinks() {
    #expect(Support.percentDecode("a%20b+c") == "a b c")
    #expect(Support.percentDecode("%D0%B4") == "д")
    #expect(Support.percentDecode("100%") == "100%")
    #expect(Support.percentDecode("%zz%4") == "%zz%4")
    #expect(Support.percentDecode("%41%") == "A%")
}

@Test func vaultPathsStayInTheVault() {
    let root = URL(fileURLWithPath: "/v", isDirectory: true)
    func path(_ rel: String) -> String? {
        if case .success(let u) = vaultPath(root, rel) { return u.path(percentEncoded: false) }
        return nil
    }
    #expect(path("a/b.md") == "/v/a/b.md")
    #expect(path("/a.md") == "/v/a.md")
    #expect(path("a//b/./c.md") == "/v/a/b/c.md")
    #expect(path("") == nil)
    #expect(path("/") == nil)
    #expect(path(".konijn/plugins/other/data.json") == nil)
    #expect(path("notes/.git/config") == nil)
    #expect(path("notes/.hidden.md") == nil)
    #expect(path("a/../b") == nil)
    #expect(path("..") == nil)
    #expect(path("./a") == nil)
    guard case .failure(let e) = vaultPath(root, "../x") else { return }
    #expect(e == .failed(#"not a path in the vault: "../x""#))
    #expect(relativePath(root, URL(fileURLWithPath: "/v/a/b.md")) == "a/b.md")
    #expect(relativePath(root, URL(fileURLWithPath: "/w/a.md")) == nil)
    #expect(relativePath(root, URL(fileURLWithPath: "/vx/a.md")) == nil)
}

@Test func listsTheVault() throws {
    let root = tempDir()
    write("1", to: root.appending(path: "b.md"))
    write("22", to: root.appending(path: "A/x.TXT"))
    write("h", to: root.appending(path: ".konijn/plugins/p/main.js"))
    write("n", to: root.appending(path: "node_modules/m.js"))
    write("t", to: root.appending(path: "A/.hidden"))
    write("t", to: root.appending(path: "Z/.dot.md"))
    let outside = tempDir("outside")
    write("o", to: outside.appending(path: "o.md"))
    try FileManager.default.createSymbolicLink(at: root.appending(path: "linked"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "alias.md"), withDestinationURL: root.appending(path: "b.md"))
    let l = listVault(root)
    #expect(l.files.map(\.path) == ["A/x.TXT", "alias.md", "b.md"])
    #expect(l.folders == ["A", "Z"])
    let x = l.files[0]
    #expect((x.name, x.stem, x.folder, x.ext, x.size) == ("x.TXT", "x", "A", "txt", 2))
    #expect(x.modified > 1_700_000_000_000)
    #expect(x.created > 1_700_000_000_000)
    #expect(x.json["ino"] == nil)
    #expect(FileEntry(path: ".env").stem == ".env")
    #expect(FileEntry(path: ".env").ext == "")
    #expect(FileEntry(path: "a.").ext == "")
}

@Test func diffsListings() {
    func f(_ path: String, ino: UInt64, size: UInt64 = 1, modified: UInt64 = 1) -> FileEntry {
        FileEntry(path: path, size: size, modified: modified, ino: ino)
    }
    let old = [f("a.md", ino: 1), f("b.md", ino: 2), f("c.txt", ino: 3), f("d.md", ino: 4)]
    let new = [f("a.md", ino: 1, modified: 2), f("c.txt", ino: 3), f("e.md", ino: 2), f("f.png", ino: 0)]
    func describe(_ e: (String, JSONValue)) -> String {
        let first = e.1[0]?["path"]?.string ?? e.1[0]?.string ?? ""
        let second = e.1[1]?.string.map { " " + $0 } ?? ""
        return "\(e.0) \(first)\(second)"
    }
    let events = diffListings(old, new).map(describe)
    #expect(events == [
        "vault:rename e.md b.md", "metadata:change e.md", "vault:create f.png",
        "vault:delete d.md",
        "vault:modify a.md", "metadata:change a.md",
    ])
}

@Test func writesAtomically() throws {
    let dir = tempDir()
    let url = dir.appending(path: "sub/settings.json")
    try writeAtomic(url, "{}")
    #expect(read(url) == "{}")
    #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "sub/settings.tmp~").path))
    #expect(Support.createFile(dir.appending(path: "new/n.md"), "x") == nil)
    #expect(read(dir.appending(path: "new/n.md")) == "x")
    #expect(Support.createFile(dir.appending(path: "new/n.md"), "y") == "File exists")
    #expect(Support.uniquePath(dir.appending(path: "new/n.md")).lastPathComponent == "n 2.md")
    write("", to: dir.appending(path: "new/n 2.md"))
    #expect(Support.uniquePath(dir.appending(path: "new/n.md")).lastPathComponent == "n 3.md")
    #expect(Support.uniquePath(dir.appending(path: "new/README")).lastPathComponent == "README 2")
}

@Test func positionsInText() {
    let text = "ab\n🎉x\nlast"
    func r(_ l1: Int, _ c1: Int, _ l2: Int, _ c2: Int) -> [Int]? {
        Support.positionRange(text, ["from": ["line": .int(l1), "ch": .int(c1)], "to": ["line": .int(l2), "ch": .int(c2)]]).map { [$0.0, $0.1] }
    }
    #expect(r(0, 0, 0, 2) == [0, 2])
    #expect(r(0, 9, 1, 0) == [2, 3])
    #expect(r(1, 1, 1, 2) == [5, 5])
    #expect(r(1, 3, 2, 4) == [6, 11])
    #expect(r(7, 0, 9, 9) == [11, 11])
    #expect(Support.positionRange(text, ["from": ["line": 0]]) == nil)
    let units = Array(text.utf16)
    #expect(Support.isBoundary(units, 3))
    #expect(!Support.isBoundary(units, 4))
    #expect(Support.isBoundary(units, 11))
    #expect(!Support.isBoundary(units, 12))
    #expect(!Support.isBoundary(units, -1))
}

@Test func jsonRoundTrips() throws {
    let text = #"{"b":[1,2.5,-3e-7,true,null],"a":{"z":"\"\\\n\t\u0001é🎉/"},"empty":{},"list":[]}"#
    let v = try #require(JSONValue.parse(text))
    #expect(v.object?.keys == ["b", "a", "empty", "list"])
    #expect(v["a"]?["z"] == "\"\\\n\t\u{1}é🎉/")
    #expect(v.serialized() == #"{"b":[1,2.5,-3e-7,true,null],"a":{"z":"\"\\\n\t\u0001é🎉/"},"empty":{},"list":[]}"#)
    #expect(JSONValue.parse(v.serialized()) == v)
    #expect(v.fileText == """
        {
          "a": {
            "z": "\\"\\\\\\n\\t\\u0001é🎉/"
          },
          "b": [
            1,
            2.5,
            -3e-7,
            true,
            null
          ],
          "empty": {},
          "list": []
        }
        """)
    #expect(JSONValue.parse(#""\ud83c\udf89""#) == "🎉")
    #expect(JSONValue.parse(#""\ud83c""#) == "\u{FFFD}")
    for bad in ["", "{", "[1,]", "{\"a\" 1}", "01", "1.", "tru", "\"\n\"", "1 2", "{'a':1}", "nul", "-", "\"\\x\""] {
        #expect(JSONValue.parse(bad) == nil, "\(bad)")
    }
    #expect(JSONValue.parse("  [ ]  ") == [])
    #expect(JSONValue.format(1e21) == "1e+21")
    #expect(JSONValue.format(.nan) == "null")
    #expect(JSONValue.format(-0.0) == "0")
    #expect(JSONValue.format(123456789012) == "123456789012")
    #expect(JSONValue.number(3).uint == 3)
    #expect(JSONValue.number(-3).uint == nil)
    #expect(JSONValue.number(3.5).uint == nil)
    // Objects compare like maps.
    #expect(JSONValue.parse(#"{"a":1,"b":2}"#) == JSONValue.parse(#"{"b":2,"a":1}"#))
}

@Test func manifests() throws {
    let m = try #require(Manifest(json: #"{"id":"x","name":"X","authorUrl":"u","main":"dist/main.js","permissions":["vault"],"extra":1}"#))
    #expect(m.authorURL == "u")
    #expect(m.mainFile == "dist/main.js")
    #expect(m.may("vault") && !m.may("clipboard"))
    #expect(m.json.serialized() == #"{"id":"x","name":"X","version":"","description":"","author":"","authorUrl":"u","main":"dist/main.js","permissions":["vault"],"konijn":null}"#)
    // Manifests written under the app's older names.
    #expect(Manifest(json: #"{"id":"x","name":"X","larch":">=0.3"}"#)?.konijn == ">=0.3")
    #expect(Manifest(json: #"{"id":"x","name":"X","safire":">=0.2"}"#)?.konijn == ">=0.2")
    #expect(Manifest(json: #"{"name":"X"}"#) == nil)
    #expect(Manifest(json: #"{"id":"x","name":"X","version":1}"#) == nil)
    #expect(Manifest(json: #"{"id":"x","name":"X","permissions":[1]}"#) == nil)
    #expect(Manifest.validID("daily-notes-2"))
    #expect(!Manifest.validID("Daily"))
    #expect(!Manifest.validID(""))
    #expect(!Manifest.validID("a_b"))
}

@Test func theBuiltInPluginIsBundled() throws {
    let daily = try #require(BuiltinPlugin.bundled.first { $0.manifest.id == "daily-notes" })
    #expect(daily.manifest.name == "Daily Notes")
    #expect(daily.manifest.version == "1.0.0")
    #expect(daily.manifest.author == "Konijn")
    #expect(daily.manifest.permissions == ["vault"])
    #expect(daily.code.contains("class DailyNotes extends konijn_1.Plugin"))
    #expect(PluginResources.prelude.contains("function receive(kind, payload)"))
}

@Test func settingDescriptors() {
    let s = PluginSetting(key: "n", spec: ["type": "number", "title": "N", "min": 1, "default": 2])
    #expect(s.kind == .number(min: 1, max: .greatestFiniteMagnitude, step: 1))
    #expect(s.defaultValue == 2)
    let c = PluginSetting(key: "c", spec: ["type": "choice", "options": [["value": "a", "title": "A"], ["value": "b"]]])
    #expect(c.kind == .choice([PluginChoice(value: "a", title: "A"), PluginChoice(value: "b", title: "b")]))
    #expect(c.title == "c")
    #expect(PluginSetting(key: "t", spec: ["type": "note"]).kind == .text)
    #expect(PluginSetting(key: "t", spec: [:]).type == "text")
    #expect(PluginSetting(key: "s", spec: ["type": "switch", "description": "D"]).kind == .toggle)
    #expect(PluginSetting(key: "f", spec: ["type": "folder"]).kind == .folder)
}

@Test func entryDescriptions() {
    var e = PluginEntry(manifest: Manifest(id: "x", name: "X", version: "1.2", description: "Does things.", author: "Me", permissions: ["vault", "clipboard", "network", "custom"]),
                        builtin: false, dir: URL(fileURLWithPath: "/v"), enabled: true, status: .off, settings: JSONObject())
    #expect(e.about == "Does things.\nVersion 1.2 · by Me · can read and change notes, use the clipboard")
    #expect(e.statusText == nil)
    e.builtin = true
    e.manifest.description = ""
    #expect(e.about == "Version 1.2 · built in · can read and change notes, use the clipboard")
    e.status = .failed("boom")
    #expect(e.statusText == "Stopped: boom")
    e.status = .starting
    #expect(e.statusText == "Starting…")
    e.manifest = Manifest(id: "x", name: "X")
    e.builtin = false
    #expect(e.about == "")
}
