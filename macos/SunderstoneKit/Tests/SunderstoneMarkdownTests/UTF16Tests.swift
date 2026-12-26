import Foundation
import SunderstoneMarkdown
import Testing

// Ranges are UTF-16 offsets: they agree with NSString / NSRange.

private func ns(_ text: String, _ r: Range<Int>) -> String {
    (text as NSString).substring(with: NSRange(location: r.lowerBound, length: r.count))
}

@Test func cyrillicOffsets() {
    let t = "# Привет **мир**\nвторая строка"
    let d = doc(t)
    #expect(d.lines[0].range == 0..<16)
    #expect(d.lines[0].content == 2..<16)
    let strong = d.lines[0].inlines[0]
    #expect(strong.kind == .strong)
    #expect(strong.range == 9..<16)
    #expect(strong.content == 11..<14)
    #expect(strong.marks == [9..<11, 14..<16])
    #expect(ns(t, strong.content) == "мир")
    #expect(d.lines[1].range == 17..<30)
    #expect(ns(t, d.lines[1].range) == "вторая строка")
}

@Test func emojiOffsets() {
    // 🎉 and 🦔 are surrogate pairs (two units each).
    let t = "🎉 **a** 🦔 #тег_1 [[Note|🦔]]"
    let d = doc(t)
    let inl = d.lines[0].inlines
    #expect(inl.map(\.kind) == [.strong, .tag, .wikiLink(target: "Note", heading: nil, embed: false)])
    #expect(inl[0].range == 3..<8)
    #expect(inl[1].range == 12..<18)
    #expect(ns(t, inl[1].range) == "#тег_1")
    #expect(inl[2].content == 26..<28)
    #expect(ns(t, inl[2].content) == "🦔")
    #expect(d.lines[0].range == 0..<(t as NSString).length)
}

@Test func cjkOffsets() {
    let t = "- [x] 日本語の**太字**テキスト ==強調==\n> [!note] 注意\n> 本文 `コード`"
    let d = doc(t)
    let l0 = d.lines[0]
    #expect(l0.list?.task?.state == "x")
    #expect(l0.content == 6..<27)
    #expect(l0.inlines.map { ns(t, $0.content) } == ["太字", "強調"])
    #expect(l0.inlines[0].range == 10..<16)
    #expect(d.lines[1].kind.callout.map { ns(t, $0.title) } == "注意")
    #expect(d.lines[2].inlines.map { ns(t, $0.content) } == ["コード"])
    #expect(d.blocks[0].range == 28..<(t as NSString).length)
}

@Test func astralLettersInTagsAndEmphasis() {
    // 𝒜 (U+1D49C) is a letter outside the BMP: it continues a tag and
    // counts as alphanumeric for emphasis flanking.
    let t = "#𝒜b x*𝒜*y"
    let d = doc(t)
    let inl = d.lines[0].inlines
    #expect(inl.map(\.kind) == [.tag, .emphasis])
    #expect(ns(t, inl[0].range) == "#𝒜b")
    #expect(inl[0].range == 0..<4)
    #expect(ns(t, inl[1].content) == "𝒜")
}

@Test func nsStringAndUTF16EntryPoints() {
    let t = "# Заголовок 🎉\n- [ ] задача 📅 2026-11-20\n"
    let a = Markdown.parse(t)
    #expect(Markdown.parse(t as NSString) == a)
    #expect(Markdown.parse(utf16: Array(t.utf16)) == a)
    #expect(a.lines.count == 3)
    #expect(a.lines[2].range == 42..<42)
}

@Test func everyInputFormParsesAlike() {
    // The parser is Rust's: String crosses as UTF-8, NSString and [UInt16]
    // as UTF-16; the model must not depend on which.
    let t = "---\ntags: [a]\n---\n# Tïtle 🎉\n- [ ] task [[Note#H|🦔]] $x^2$\n```swift\nlet x = 1\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n"
    let fromString = Markdown.parse(t)
    #expect(Markdown.parse(t as NSString) == fromString)
    #expect(Markdown.parse(NSTextStorageLike(t).string) == fromString)
    #expect(Markdown.parse(utf16: Array(t.utf16)) == fromString)
    #expect(fromString.lines.count == t.split(separator: "\n", omittingEmptySubsequences: false).count)
}

@Test func loneSurrogatesKeepTheirUnit() {
    // A lone lead surrogate, then **b**: offsets count it as one unit.
    let units: [UInt16] = [0xD83C, 0x20, 0x2A, 0x2A, 0x62, 0x2A, 0x2A]
    let d = Markdown.parse(utf16: units)
    #expect(d.lines.count == 1)
    #expect(d.lines[0].range == 0..<7)
    #expect(d.lines[0].inlines.map(\.range) == [2..<7])
}

/// An NSMutableString, like the text storage's string the editor parses.
private struct NSTextStorageLike {
    let string: NSString
    init(_ text: String) { string = NSMutableString(string: text) }
}
