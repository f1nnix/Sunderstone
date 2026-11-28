import Foundation
import Testing
@testable import KonijnEditor

// What `konijn editor select` asks of the editor: lines, finds, the line
// of an offset (UTF-16, lines 1-based).

@Test func linesAreFoundWithoutTheirLineBreaks() {
    let text = "Spec\nline two\n😀 three\n"
    #expect(TextQueries.lineRange(text, line: 1) == NSRange(location: 0, length: 4))
    #expect(TextQueries.lineRange(text, line: 2) == NSRange(location: 5, length: 8))
    // The emoji is two UTF-16 units.
    #expect(TextQueries.lineRange(text, line: 3) == NSRange(location: 14, length: 8))
    #expect(TextQueries.lineRange(text, line: 4) == nil, "no empty line after the last line break")
    #expect(TextQueries.lineRange(text, line: 0) == nil)
    #expect(TextQueries.lineCount(text) == 3)
    #expect(TextQueries.lineRange("a\n\nb", line: 2) == NSRange(location: 2, length: 0))
    #expect(TextQueries.lineRange("last", line: 1) == NSRange(location: 0, length: 4))
    #expect(TextQueries.lineRange("", line: 1) == NSRange(location: 0, length: 0))
    #expect(TextQueries.lineCount("") == 1)
    #expect(TextQueries.lineCount("a\nb") == 2)
}

@Test func findGoesOnAfterTheCaretThenFromTheTop() {
    let text = "Line one\nline two\nLINE three"
    #expect(TextQueries.find("line", in: text, from: 0) == NSRange(location: 0, length: 4))
    #expect(TextQueries.find("line", in: text, from: 4) == NSRange(location: 9, length: 4), "case aside")
    #expect(TextQueries.find("line", in: text, from: 13) == NSRange(location: 18, length: 4))
    #expect(TextQueries.find("line", in: text, from: 22) == NSRange(location: 0, length: 4), "around from the top")
    #expect(TextQueries.find("nowhere", in: text, from: 0) == nil)
    #expect(TextQueries.find("", in: text, from: 0) == nil)
    #expect(TextQueries.find("one", in: text, from: 999) == NSRange(location: 5, length: 3))
}

@Test func anOffsetsLine() {
    let text = "a\nbb\n\nccc"
    #expect(TextQueries.line(at: 0, in: text) == 1)
    #expect(TextQueries.line(at: 1, in: text) == 1, "on the line break: still its line")
    #expect(TextQueries.line(at: 2, in: text) == 2)
    #expect(TextQueries.line(at: 5, in: text) == 3)
    #expect(TextQueries.line(at: 6, in: text) == 4)
    #expect(TextQueries.line(at: 99, in: text) == 4)
}
