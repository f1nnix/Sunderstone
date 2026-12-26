import Foundation
import Testing
@testable import SunderstoneCore

private func apply(_ old: String, _ edits: [(range: Range<Int>, text: String)]) -> String {
    let s = NSMutableString(string: old)
    for e in edits.reversed() {
        s.replaceCharacters(in: NSRange(location: e.range.lowerBound, length: e.range.count), with: e.text)
    }
    return s as String
}

@Test func editsReproduceNewText() {
    let cases = [
        ("", "new\n"),
        ("a\nb\nc\n", "a\nB\nc\n"),
        ("a\nb\nc\n", "a\nc\n"),
        ("a\nb", "a\nb\nc"),
        ("héllo\nwörld\n", "héllo\nмир\n"),
        ("😀\nx\n", "😀\ny\n"),
        ("same", "same"),
    ]
    for (old, new) in cases {
        #expect(apply(old, Merge.edits(from: old, to: new)) == new, "\(old) -> \(new)")
    }
}

@Test func editsTouchOnlyChangedLines() {
    let e = Merge.edits(from: "keep\nold\nkeep\n", to: "keep\nnew\nkeep\n")
    #expect(e.count == 1)
    #expect(e[0].range == 5..<9)
    #expect(e[0].text == "new\n")
}

@Test func editOffsetsAreUTF16() {
    let e = Merge.edits(from: "😀\nold\n", to: "😀\nnew\n")
    #expect(e.count == 1)
    #expect(e[0].range == 3..<7)
}
