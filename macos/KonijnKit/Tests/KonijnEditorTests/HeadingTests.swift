import Foundation
import Testing
@testable import KonijnEditor
import KonijnMarkdown

// Headings: Contents' list (NoteContents) and heading folds (HeadingFolds,
// the fold commands' targets in Folding.swift, what OutlineView hides).

private let guide = """
# Guide
Intro.

## Setup
Steps.
### Details **bold** [[Home|home]] ^d1
More.

## Use
- a
\t- b
> # Quoted
"""

@Test func contentsListsHeadingsAsTheyRead() {
    let doc = Markdown.parse(guide)
    let h = NoteContents.headings(doc, text: guide as NSString)
    #expect(h.map(\.title) == ["Guide", "Setup", "Details bold home", "Use"])
    #expect(h.map(\.level) == [1, 2, 3, 2])
    #expect(h.map(\.line) == [0, 3, 5, 8])
}

@Test func aHeadingsSectionRunsToTheNextOfItsLevelOrHigher() {
    let doc = Markdown.parse(guide)
    #expect(HeadingFolds.section(doc, 0) == 1..<12, "H1: to the end")
    #expect(HeadingFolds.section(doc, 3) == 4..<8, "H2: to the next H2, its H3 included")
    #expect(HeadingFolds.section(doc, 5) == 6..<8)
    #expect(HeadingFolds.section(doc, 1) == nil, "not a heading")
    #expect(HeadingFolds.section(doc, 11) == nil, "a heading in a quote doesn't fold")
    let empty = Markdown.parse("# A\n\n# B\ntext")
    #expect(HeadingFolds.section(empty, 0) == nil, "only blank lines under it")
    #expect(HeadingFolds.heading(above: 6, doc) == 5)
    #expect(HeadingFolds.heading(above: 5, doc) == 3, "a heading's is its parent's")
    #expect(HeadingFolds.heading(above: 0, doc) == nil)
}

@Test func aFoldedHeadingHidesItsSection() {
    let m = TextModel(guide)
    let setup = m.lineRange(3).lowerBound
    let view = OutlineView(outline: m.outline, doc: m.doc, folded: [setup], focus: nil)
    #expect(view.foldedHeadings == [3])
    #expect(Array(view.hidden) == [4, 5, 6, 7])
}

@Test func foldFoldsTheItemThenTheHeadingAndGoesOutward() {
    // On an item with children: the item.
    var m = TextModel(guide, selection: .caret(TextModel(guide).lineRange(9).upperBound))
    #expect(m.foldTarget(folded: [], focus: nil, focusLines: nil)?.start == m.lineRange(9).lowerBound)
    // In a section's text: its heading, the caret to the heading.
    m = TextModel(guide, selection: .caret(TextModel(guide).lineRange(6).lowerBound))
    let t = m.foldTarget(folded: [], focus: nil, focusLines: nil)
    #expect(t?.start == m.lineRange(5).lowerBound)
    #expect(t?.caret == m.lineRange(5).upperBound)
    // On a heading: it; folded already: the one above.
    m = TextModel(guide, selection: .caret(TextModel(guide).lineRange(5).upperBound))
    #expect(m.foldTarget(folded: [], focus: nil, focusLines: nil)?.start == m.lineRange(5).lowerBound)
    let up = m.foldTarget(folded: [m.lineRange(5).lowerBound], focus: nil, focusLines: nil)
    #expect(up?.start == m.lineRange(3).lowerBound)
    #expect(up?.caret == m.lineRange(3).upperBound)
    // With a block focused, headings don't fold.
    #expect(m.foldTarget(folded: [], focus: 0, focusLines: 0..<1) == nil)
    // Unfold: the folded heading the caret is on.
    #expect(m.unfoldTarget(folded: [m.lineRange(5).lowerBound]) == m.lineRange(5).lowerBound)
    #expect(m.unfoldTarget(folded: []) == nil)
}

@Test func foldAllTakesItemsAndHeadings() {
    let m = TextModel(guide)
    let starts = Set(m.foldableStarts)
    #expect(starts == Set([0, 3, 5, 8, 9].map { m.lineRange($0).lowerBound }), "the headings, and the item with children")
    #expect(m.canFold(line: 8) && !m.canFold(line: 10))
}
