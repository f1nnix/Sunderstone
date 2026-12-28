import SunderstoneMarkdown
import Testing

// Ported from crates/markdown/src/properties.rs.

@Test func readsTheUsualShapes() {
    let text =
        "---\nchecklist: true\nstatus: active\ntags:\n  - home\n  - \"trip\"\naliases: [One, 'Two']\ncreated: 2026-11-13\norder: 3\nempty:\n---\n# Body\nchecklist: false\n"
    let p = parseProperties(text)
    #expect(p.isTrue("checklist"))
    #expect(p.isTrue("Checklist"))
    #expect(p.get("status") == .text("active"))
    #expect(p.get("tags") == .list(["home", "trip"]))
    #expect(p.get("aliases") == .list(["One", "Two"]))
    #expect(p.get("created") == .date(LocalDate(year: 2026, month: 11, day: 13)!))
    #expect(p.get("order") == .number(3))
    #expect(p.get("empty") == .empty)
    #expect(!p.isTrue("missing"))
}

@Test func noOrBrokenFrontmatter() {
    #expect(parseProperties("# Note\nchecklist: true\n").isEmpty)
    #expect(parseProperties("---\nchecklist: true\n").isEmpty)
    #expect(parseProperties("").isEmpty)
    #expect(parseProperties("---\r\nchecklist: true\r\n---\r\n").isTrue("checklist"))
    #expect(!parseProperties("---\nchecklist: \"true\"\n---\n").isTrue("checklist"))
}

@Test func setsAndRemovesKeysInPlace() {
    let text = "---\ntags:\n  - a\nstatus: x\n---\nBody\n"
    let added = setProperty(text, key: "checklist", value: "true")
    #expect(added == "---\ntags:\n  - a\nstatus: x\nchecklist: true\n---\nBody\n")
    let changed = setProperty(added, key: "checklist", value: "false")
    #expect(changed == "---\ntags:\n  - a\nstatus: x\nchecklist: false\n---\nBody\n")
    let replacedList = setProperty(text, key: "tags", value: "[b]")
    #expect(replacedList == "---\ntags: [b]\nstatus: x\n---\nBody\n")
    #expect(removeProperty(added, key: "checklist") == text)
    #expect(removeProperty(text, key: "tags") == "---\nstatus: x\n---\nBody\n")
    // Created and removed whole.
    let fresh = setProperty("# Body\n", key: "checklist", value: "true")
    #expect(fresh == "---\nchecklist: true\n---\n# Body\n")
    #expect(removeProperty(fresh, key: "checklist") == "# Body\n")
    #expect(removeProperty("# Body\n", key: "checklist") == "# Body\n")
}

// ----- added -----------------------------------------------------------------

@Test func scalarShapes() {
    let text =
        "---\na: 1.5e3\nb: .5\nc: 0x10\nd: -inf\ne: NULL\nf: ~\ng: yes\nh: Off\ni: 2026-11-13T10:00\nj: 2026-1-5\nk: []\nl: [a, , \"b\"]\n\"q\": quoted key\nm: Привет\n---\n"
    let p = parseProperties(text)
    #expect(p.get("a") == .number(1500))
    #expect(p.get("b") == .number(0.5))
    #expect(p.get("c") == .text("0x10"))  // Rust's f64 parser has no hex
    #expect(p.get("d") == .number(-.infinity))
    #expect(p.get("e") == .empty)
    #expect(p.get("f") == .empty)
    #expect(p.get("g") == .bool(true))
    #expect(p.get("h") == .bool(false))
    #expect(p.get("i") == .date(LocalDate(year: 2026, month: 11, day: 13)!))
    #expect(p.get("j") == .text("2026-1-5"))  // shorter than ten bytes
    #expect(p.get("k") == .list([]))
    #expect(p.get("l") == .list(["a", "b"]))
    #expect(p.get("q") == .text("quoted key"))
    #expect(p["m"] == .text("Привет"))
    #expect(p.entries.map(\.key) == ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "q", "m"])
}

@Test func nonASCIIKeysAndValuesSurviveEdits() {
    let text = "---\nзаголовок: Привет 🎉\nstatus: x\n---\nТекст\n"
    let set = setProperty(text, key: "status", value: "готово")
    #expect(set == "---\nзаголовок: Привет 🎉\nstatus: готово\n---\nТекст\n")
    #expect(parseProperties(set).get("заголовок") == .text("Привет 🎉"))
    #expect(removeProperty(set, key: "заголовок") == "---\nstatus: готово\n---\nТекст\n")
}
