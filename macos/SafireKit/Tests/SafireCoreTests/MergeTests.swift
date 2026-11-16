import Foundation
import Testing
@testable import SafireCore

private func apply(_ old: String, _ edits: [(range: Range<Int>, text: String)]) -> String {
    let s = NSMutableString(string: old)
    for e in edits.reversed() {
        s.replaceCharacters(in: NSRange(location: e.range.lowerBound, length: e.range.count), with: e.text)
    }
    return s as String
}

@Test func onlyDiskChanged() {
    #expect(Merge.reconcile(base: "a\n", ours: "a\n", theirs: "b\n") == .takeTheirs)
}

@Test func nothingNewOnDisk() {
    #expect(Merge.reconcile(base: "a\n", ours: "a\nmine\n", theirs: "a\n") == .nothing)
    #expect(Merge.reconcile(base: "a\n", ours: "same\n", theirs: "same\n") == .nothing)
}

@Test func separateEditsMerge() {
    let base = "one\ntwo\nthree\nfour\n"
    let ours = "one EDIT\ntwo\nthree\nfour\n"
    let theirs = "one\ntwo\nthree\nfour THEIRS\nfive\n"
    #expect(Merge.reconcile(base: base, ours: ours, theirs: theirs) == .merged("one EDIT\ntwo\nthree\nfour THEIRS\nfive\n"))
}

@Test func sameLineConflicts() {
    #expect(Merge.reconcile(base: "x\n", ours: "mine\n", theirs: "theirs\n") == .conflict)
}

@Test func neighbouringLinesConflict() {
    #expect(Merge.reconcile(base: "a\nb\n", ours: "A\nb\n", theirs: "a\nB\n") == .conflict)
}

@Test func identicalChangesOnBothSidesMerge() {
    let base = "a\nb\nc\n"
    #expect(Merge.reconcile(base: base, ours: "a\nB\nc\nmine\n", theirs: "a\nB\nc\n") == .nothing)
    #expect(Merge.reconcile(base: base, ours: "x\na\nB\nc\n", theirs: "a\nB\nc\ny\n") == .merged("x\na\nB\nc\ny\n"))
}

@Test func missingFinalNewline() {
    #expect(Merge.reconcile(base: "a\nb", ours: "A\nb", theirs: "a\nb\n\nc\nd") == .conflict)
    #expect(Merge.reconcile(base: "a\nb\nc\nd", ours: "A\nb\nc\nd", theirs: "a\nb\nc\nD") == .merged("A\nb\nc\nD"))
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
