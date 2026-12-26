import Foundation
import Testing

@testable import SunderstoneBlocks

@Suite struct BaseTests {
    let notes = [
        BaseNote(path: "r/a.md", name: "Борщ", folder: "r", tags: ["еда/суп"], properties: "---\nid: 1\ntime: 20\nkcal: 121.6\nweight: 475\nlabels:\n  - Веге\n  - Суп\ncover: \"[[a.jpg]]\"\nfavorite: true\ndate: 2026-12-01\ncuisine: Россия\n---\n"),
        BaseNote(path: "r/x/b.md", name: "Паста", folder: "r/x", tags: ["еда"], properties: "---\nid: 2\ntime: 45\nkcal: 100\nweight: 300\nlabels:\n  - Мясо\ndate: 2026-10-01\ncuisine: Италия\n---\n"),
        BaseNote(path: "c.md", name: "Прочее", folder: "", properties: ""),
        BaseNote(path: "r/d.md", name: "Суп 10", folder: "r", properties: "---\nid: 3\ntime:\n---\n"),
        BaseNote(path: "r/e.md", name: "Суп 9", folder: "r", properties: "---\nid: 4\nfavorite: false\n---\n"),
    ]

    func names(_ filter: String) -> [String] {
        let b = Base("filters:\n  and:\n    - \(filter)\nviews:\n  - type: table\n    name: A\n")
        let r = b.rows(0, of: notes)
        #expect(r.error == nil, "\(filter): \(r.error ?? "")")
        return r.groups.flatMap(\.rows).map(\.name)
    }

    @Test func yaml() {
        let y = Yaml("# c\na: 1\nb:\n  - x: 1 # one\n    y: \"q: \\\"z\\\"\"\n  - 'it''s'\n  - [a, \"b, c\", {k: v}]\nc:\n- 1\n- 2\nd: |\n  one\n    two\n\ne: file.x == \"a: b\"\nf:\n")
        #expect(y["a"]?.number == 1)
        #expect(y["b"]?.items[0]["y"]?.string == "q: \"z\"")
        #expect(y["b"]?.items[0]["x"] == .text("1"))
        #expect(y["b"]?.items[1] == .quoted("it's"))
        #expect(y["b"]?.items[2].items[1] == .quoted("b, c"))
        #expect(y["b"]?.items[2].items[2]["k"] == .text("v"))
        #expect(y["c"]?.items.count == 2)
        #expect(y["d"]?.string == "one\n  two")
        #expect(y["e"]?.string == nil || y["e"]?.string == "file.x == \"a: b\"")
        #expect(y["f"] == Yaml.none)
        // Nonsense ends.
        for s in ["- - -", "a:\n b\n  c: d\n e", "[", "{a", ": :", "\"", "a: [1, 2", "  x: 1\ny: 2", "- a\n  b", "|\n x"] { _ = Yaml(s) }
    }

    @Test func filters() {
        #expect(names("file.inFolder(\"r\")") == ["Борщ", "Паста", "Суп 9", "Суп 10"])
        #expect(names("file.folder == \"r\"").count == 3)
        #expect(names("file.ext == \"md\"").count == 5)
        #expect(names("note.time <= 20") == ["Борщ"])
        #expect(names("time > 0") == ["Борщ", "Паста"])
        #expect(names("note.favorite == true") == ["Борщ"])
        #expect(names("note.labels.contains(\"Веге\")") == ["Борщ"])
        #expect(names("file.hasTag(\"еда\")") == ["Борщ", "Паста"])
        #expect(names("file.tags.contains(\"еда\")") == ["Паста"])
        #expect(names("date > date(\"2026-11-01\")") == ["Борщ"])
        #expect(names("cuisine != \"Италия\" && file.name.startsWith(\"Б\")") == ["Борщ"])
        #expect(names("!time.isEmpty() || id == 4") == ["Борщ", "Паста", "Суп 9"])
        #expect(names("(id + 1) * 2 - 1 == 5") == ["Паста"])
        #expect(names("labels.filter(value == \"Мясо\").length > 0") == ["Паста"])
        #expect(names("cover == link(\"a.jpg\")") == ["Борщ"])
        #expect(names("file.hasProperty(\"favorite\")") == ["Борщ", "Суп 9"])
    }

    @Test func nested() {
        let b = Base("filters:\n  or:\n    - and:\n        - time > 0\n        - not:\n            - cuisine == \"Италия\"\n    - id == 4\nviews:\n  - type: table\n")
        #expect(b.rows(0, of: notes).groups[0].rows.map(\.name) == ["Борщ", "Суп 9"])
    }

    @Test func columns() {
        let b = Base("formulas:\n  portion: (note.kcal * note.weight / 100).round()\n  loop: formula.loop + 1\nproperties:\n  note.time:\n    displayName: Минут\nviews:\n  - type: cards\n    name: К\n    order:\n      - file.name\n      - time\n      - formula.portion\n      - formula.loop\n      - labels\n    sort:\n      - property: note.time\n        direction: DESC\n    image: note.cover\n    imageAspectRatio: 0.56\n    cardSize: 260\n")
        let r = b.rows(0, of: notes)
        #expect(r.error == nil)
        #expect(r.groups[0].rows.map(\.name) == ["Паста", "Борщ", "Прочее", "Суп 9", "Суп 10"])
        #expect(r.groups[0].rows[1].values.map(\.shown) == ["Борщ", "20", "578", "", "Веге, Суп"])
        #expect(r.groups[0].rows[1].image == .link("a.jpg", "a.jpg"))
        #expect(b.title("time") == "Минут" && b.title("file.name") == "Название" && b.title("formula.portion") == "portion")
        #expect(b.views[0].kind == .cards && b.views[0].imageRatio == 0.56 && b.views[0].cardSize == 260)
        #expect(b.rows(0, of: notes, again: .init("file.name", down: true)).groups[0].rows[0].name == "Суп 10")
    }

    @Test func groups() {
        let b = Base("views:\n  - type: table\n    name: A\n    groupBy:\n      property: cuisine\n      direction: ASC\n    order:\n      - file.name\n")
        let r = b.rows(0, of: notes)
        #expect(r.groups.map(\.title) == ["Италия", "Россия", "Без значения"])
        #expect(r.count == 5)
    }

    @Test func mistakes() {
        let b = Base("views:\n  - type: table\n    filters: 'time >'\n  - type: table\n    filters: strange(1)\n  - type: map\n    name: K\n")
        #expect(b.rows(0, of: notes).error != nil && b.rows(0, of: notes).count == 0)
        #expect(b.rows(1, of: notes).error != nil)
        #expect(b.rows(2, of: notes).count == 5)
        #expect(Base("").rows(0, of: notes).count == 5)
        for s in ["", "(", "a.", "a[", "1 +", "\"", "a b", "@", "if(1)", "[1,", "- - 1", "!"] { _ = try? BaseFormula.read(s) }
    }

    /// The bases of the folder in SUNDERSTONE_CHECK, if it's given.
    @Test func real() throws {
        guard let root = ProcessInfo.processInfo.environment["SUNDERSTONE_BASES"] else { return }
        let u = URL(filePath: root)
        var notes: [BaseNote] = [], bases: [URL] = []
        for case let f as URL in FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)! {
            if f.pathExtension == "base" { bases.append(f) }
            guard f.pathExtension == "md", let t = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let path = String(f.path(percentEncoded: false).dropFirst(root.count + 1)), dir = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            let end = t.hasPrefix("---\n") ? t.range(of: "\n---", range: t.index(t.startIndex, offsetBy: 3)..<t.endIndex) : nil
            notes.append(BaseNote(path: path, name: f.deletingPathExtension().lastPathComponent, folder: dir, properties: end.map { String(t[..<$0.upperBound]) } ?? ""))
        }
        for f in bases {
            let b = Base(try String(contentsOf: f, encoding: .utf8))
            for i in b.views.indices {
                let start = ContinuousClock.now
                let r = b.rows(i, of: notes)
                let filled = b.views[i].order.indices.map { c in r.groups.reduce(0) { $0 + $1.rows.filter { !$0.values[c].isEmpty }.count } }
                print("BASE", f.lastPathComponent, "|", b.views[i].name, "| rows", r.count, "groups", r.groups.count, "filled", filled, r.error ?? "", (ContinuousClock.now - start))
            }
        }
    }
}
