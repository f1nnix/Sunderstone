import Foundation
import Testing
@testable import KonijnEditor

// Editing commands as pure functions: "|" marks the caret, "[…]" or "«…»"
// a selection (anchor at the start), in both the input and the expectation.

/// Parse a marked-up text into (text, selection).
func marked(_ s: String, caret: Character = "|") -> (String, Selection) {
    var out = ""
    var anchor: Int?
    var head: Int?
    var reversed = false
    for ch in s {
        switch ch {
        case caret: head = out.utf16.count; anchor = anchor ?? head
        case "«": anchor = out.utf16.count
        case "»": head = out.utf16.count
        case "‹": head = out.utf16.count; reversed = true
        case "›": anchor = out.utf16.count
        default: out.append(ch)
        }
    }
    _ = reversed
    let h = head ?? out.utf16.count
    return (out, Selection(anchor ?? h, h))
}

func render(_ text: String, _ sel: Selection, caret: String = "|") -> String {
    let ns = NSMutableString(string: text)
    if sel.isEmpty {
        ns.insert(caret, at: sel.head)
    } else {
        let r = sel.range
        ns.insert("»", at: r.upperBound)
        ns.insert("«", at: r.lowerBound)
    }
    return ns as String
}

/// Run a command on marked input and render the result the same way.
func run(_ input: String, options: EditOptions = EditOptions(), caret: Character = "|", _ command: (TextModel, EditOptions) -> EditPlan) -> String {
    let (text, sel) = marked(input, caret: caret)
    let model = TextModel(text, selection: sel)
    let c = String(caret)
    switch command(model, options) {
    case .none:
        return render(text, sel, caret: c)
    case let .select(s):
        return render(text, s, caret: c)
    case let .edit(edits, s, _):
        return render(applying(edits, to: text), s, caret: c)
    }
}

/// Tables use "‸" for the caret, since "|" is their pipe.
func runTable(_ input: String, options: EditOptions = opts, _ command: (TextModel, EditOptions) -> EditPlan) -> String {
    run(input, options: options, caret: "‸", command)
}

let today = { () -> Date in
    var c = DateComponents()
    c.year = 2026; c.month = 11; c.day = 16
    return Calendar.current.date(from: c)!
}()

let opts = EditOptions(autoPair: true, indentUnit: "\t", editing: true, today: today)

// MARK: - Enter

@Test func enterContinuesBullets() {
    #expect(run("- one|", options: opts) { $0.newline(options: $1) } == "- one\n- |")
    #expect(run("* one|", options: opts) { $0.newline(options: $1) } == "* one\n* |")
    #expect(run("\t- one|", options: opts) { $0.newline(options: $1) } == "\t- one\n\t- |")
    #expect(run("- o|ne", options: opts) { $0.newline(options: $1) } == "- o\n- |ne")
}

@Test func enterContinuesTasksUnchecked() {
    #expect(run("- [ ] a|", options: opts) { $0.newline(options: $1) } == "- [ ] a\n- [ ] |")
    #expect(run("- [x] a|", options: opts) { $0.newline(options: $1) } == "- [x] a\n- [ ] |")
}

@Test func enterOnEmptyItemEndsTheList() {
    #expect(run("- a\n- |", options: opts) { $0.newline(options: $1) } == "- a\n|")
    #expect(run("- a\n\t- |", options: opts) { $0.newline(options: $1) } == "- a\n- |")
    #expect(run("> - |", options: opts) { $0.newline(options: $1) } == "> |")
}

@Test func enterNumbersAndRenumbers() {
    #expect(run("1. a|", options: opts) { $0.newline(options: $1) } == "1. a\n2. |")
    #expect(run("3) a|", options: opts) { $0.newline(options: $1) } == "3) a\n4) |")
    #expect(run("1. a|\n2. b\n3. c", options: opts) { $0.newline(options: $1) } == "1. a\n2. |\n3. b\n4. c")
    // Deeper items and blank lines are skipped; a higher level stops it.
    #expect(run("1. a\n2. b|\n\t1. x\n\n3. c", options: opts) { $0.newline(options: $1) } == "1. a\n2. b\n\t1. |\n\t2. x\n\n3. c")
    #expect(run("1. a\n\t1. x|\n2. b\n\n3. c", options: opts) { $0.newline(options: $1) } == "1. a\n\t1. x\n\t2. |\n2. b\n\n3. c")
    #expect(run("1. a|\n2. b\n\n3. c", options: opts) { $0.newline(options: $1) } == "1. a\n2. |\n3. b\n\n4. c")
}

@Test func outlineBlocksMoveFoldAndFocus() {
    // Move Block takes what is under a block along, among its siblings.
    #expect(run("- a\n\t- a1\n- b|\n\t- b1\n- c", options: opts) { m, _ in m.moveBlockUp() } == "- b|\n\t- b1\n- a\n\t- a1\n- c")
    #expect(run("- a|\n\t- a1\n- b", options: opts) { m, _ in m.moveBlockDown() } == "- b\n- a|\n\t- a1")
    #expect(run("- a\n\t- x|\n- b", options: opts) { m, _ in m.moveBlockUp() } == "- a\n\t- x|\n- b")
    // Return at an item's end with children: its first child; folded: a sibling after them.
    #expect(run("- a|\n\t- b", options: opts) { $0.newline(options: $1) } == "- a\n\t- |\n\t- b")
    var folded = opts
    folded.folded = [0]
    #expect(run("- a|\n\t- b\n- c", options: folded) { $0.newline(options: $1) } == "- a\n\t- b\n- |\n- c")
    var focus = opts
    focus.focusRoot = 0
    #expect(run("- a|", options: focus) { $0.newline(options: $1) } == "- a\n\t- |")
    // Previous / Next Block.
    #expect(run("- a|\n\t- x\n- b", options: opts) { m, _ in m.stepBlock(1) } == "- a\n\t- x\n- |b")
    // What folds and focus hide.
    let m = TextModel("- a\n\t- x\n\t\t- y\n- b")
    let folds = OutlineView(outline: m.outline, doc: m.doc, folded: [0], focus: nil)
    #expect(folds.hidden == IndexSet(integersIn: 1..<3))
    #expect(folds.foldedItems == [0])
    let focused = OutlineView(outline: m.outline, doc: m.doc, folded: [], focus: m.lineRange(1).lowerBound)
    #expect(focused.hidden == IndexSet([0, 3]))
    #expect(focused.focusLevel == 1)
}

@Test func outlineNotesKeepEveryLineInABlock() {
    var o = opts
    o.outline = true
    // Shapes.
    #expect(TextModel("").isOutlineShaped)
    #expect(TextModel("---\na: 1\n---\n- a\n  more\n\t- b\n\n- c\n  | x |\n  |---|\n").isOutlineShaped)
    #expect(!TextModel("- a\nplain\n").isOutlineShaped)
    #expect(TextModel("- a\n\t  > b\n\t  >\n\t  > c\n").isOutlineShaped)
    // Typing on an empty line starts a block (pairs as ever).
    #expect(run("|", options: o) { $0.type("h", options: $1) } == "- h|")
    #expect(run("|", options: o) { $0.type("(", options: $1) } == "- (|)")
    #expect(run("- a\n|", options: o) { $0.type("b", options: $1) } == "- a\n- b|")
    // Return: an empty top-level item makes another; text outside blocks and
    // continuation lines make blocks.
    #expect(run("- a\n- |", options: o) { $0.newline(options: $1) } == "- a\n- \n- |")
    #expect(run("plain|", options: o) { $0.newline(options: $1) } == "plain\n- |")
    #expect(run("\t- a\n\t  more|", options: o) { $0.newline(options: $1) } == "\t- a\n\t  more\n\t- |")
    // ⇧Return adds a line to the block; typing there stays in it.
    #expect(run("\t- a|", options: o) { $0.softNewline(options: $1) } == "\t- a\n\t  |")
    #expect(run("\t- a\n\t  |", options: o) { $0.type("x", options: $1) } == "\t- a\n\t  x|")
    #expect(run("plain|", options: o) { $0.softNewline(options: $1) } == "plain\n|")
    // ⌫ at a top-level item's start joins it to the line above.
    #expect(run("- a\n\t- b\n- |c", options: o) { $0.backspace(options: $1) } == "- a\n\t- b|c")
    #expect(run("- a\n- |", options: o) { $0.backspace(options: $1) } == "- a|")
    #expect(run("- |a", options: o) { $0.backspace(options: $1) } == "- |a")
    #expect(run("# T\n- |a", options: o) { $0.backspace(options: $1) } == "# T\n- |a")
    #expect(run("# T\n- |", options: o) { $0.backspace(options: $1) } == "# T|")
    #expect(run("- a\n  ```\n  x\n  ```\n- |b", options: o) { $0.backspace(options: $1) } == "- a\n  ```\n  x\n  ```|\n- b")
    // Pasted paragraphs become blocks.
    #expect(run("- x|", options: o) { m, o in m.paste("one\n\ntwo\n- three", options: o) } == "- xone\n- two\n- three|")
    #expect(run("|", options: o) { m, o in m.paste("one\ntwo\n\nthree", options: o) } == "- one\n  two\n- three|")
    #expect(run("- x|", options: o) { m, o in m.paste("single", options: o) } == "- xsingle|")
    #expect(run("\t- x|", options: o) { m, o in m.paste("if a:\n    b()\n\nc\n", options: o) } == "\t- xif a:\n\t      b()\n\n\t  c|")
    #expect(run("|", options: o) { m, o in m.paste("def f():\n  pass", options: o) } == "- def f():\n    pass|")
    #expect(run("- a\n\t- x|", options: o) { m, o in m.paste("one\n\ntwo", options: o) } == "- a\n\t- xone\n\t- two|")
    #expect(run("|", options: o) { $0.type("-", options: $1) } == "-|")
    // Convert to Outline.
    #expect(run("# H\nsome te|xt\n", options: o) { m, _ in m.convertToOutline() } == "- # H\n\t- some te|xt\n")
    #expect(run("- a|", options: o) { m, _ in m.convertToOutline() } == "- a|")
    // Documents as ever.
    #expect(run("P\n- one\n- |", options: opts) { $0.newline(options: $1) } == "P\n- one\n|")
    #expect(run("|", options: opts) { $0.type("h", options: $1) } == "h|")
}

@Test func enterBeforeTheMarkerInsertsAPlainNewline() {
    #expect(run("|- a", options: opts) { $0.newline(options: $1) } == "\n|- a")
}

@Test func enterInQuotesAndCallouts() {
    #expect(run("> a|", options: opts) { $0.newline(options: $1) } == "> a\n> |")
    #expect(run(">> a|", options: opts) { $0.newline(options: $1) } == ">> a\n>> |")
    #expect(run("> a\n> |", options: opts) { $0.newline(options: $1) } == "> a\n|")
    #expect(run("> [!note]|", options: opts) { $0.newline(options: $1) } == "> [!note]\n> |")
}

@Test func enterInCode() {
    #expect(run("```\n  let a|\n```", options: opts) { $0.newline(options: $1) } == "```\n  let a\n  |\n```")
    // An unclosed fence closes itself.
    #expect(run("```swift|", options: opts) { $0.newline(options: $1) } == "```swift\n|\n```")
    #expect(run("  ~~~|", options: opts) { $0.newline(options: $1) } == "  ~~~\n  |\n  ~~~")
}

@Test func enterInContinuationParagraphs() {
    #expect(run("- a\n  b|", options: opts) { $0.newline(options: $1) } == "- a\n  b\n  |")
}

@Test func softNewline() {
    #expect(run("- a|", options: opts) { m, _ in m.softNewline() } == "- a\n|")
}

// MARK: - Backspace / Delete

@Test func backspaceAtItemContentStart() {
    #expect(run("- [ ] |x", options: opts) { $0.backspace(options: $1) } == "- |x")
    #expect(run("- |x", options: opts) { $0.backspace(options: $1) } == "|x")
    #expect(run("\t- |x", options: opts) { $0.backspace(options: $1) } == "- |x")
}

@Test func backspaceAtQuotePrefixEnd() {
    #expect(run("> |x", options: opts) { $0.backspace(options: $1) } == "|x")
    #expect(run("> > |x", options: opts) { $0.backspace(options: $1) } == "> |x")
}

@Test func backspaceDeletesPairs() {
    #expect(run("(|)", options: opts) { $0.backspace(options: $1) } == "|")
    #expect(run("`|`", options: opts) { $0.backspace(options: $1) } == "|")
    #expect(run("a|b", options: opts) { $0.backspace(options: $1) } == "|b")
    #expect(run("|", options: opts) { $0.backspace(options: $1) } == "|")
}

@Test func backspaceDeletesWholeGraphemes() {
    #expect(run("a👍🏽|", options: opts) { $0.backspace(options: $1) } == "a|")
    #expect(run("é|", options: opts) { $0.backspace(options: $1) } == "|")
    #expect(run("|🇺🇦x", options: opts) { $0.deleteForward(options: $1) } == "|x")
}

@Test func deleteToLineEndJoinsAtTheEnd() {
    #expect(run("ab|cd\nef", options: opts) { m, _ in m.deleteToLineEnd() } == "ab|\nef")
    #expect(run("abcd|\nef", options: opts) { m, _ in m.deleteToLineEnd() } == "abcd|ef")
}

@Test func wordDeletion() {
    #expect(run("one two|", options: opts) { m, _ in m.deleteWordLeft() } == "one |")
    #expect(run("one\n|two", options: opts) { m, _ in m.deleteWordLeft() } == "|two")
    #expect(run("|one two", options: opts) { m, _ in m.deleteWordRight() } == "| two")
}

// MARK: - Typing

@Test func autoPairs() {
    #expect(run("|", options: opts) { $0.type("(", options: $1) } == "(|)")
    #expect(run("|x", options: opts) { $0.type("(", options: $1) } == "(|x")
    #expect(run("|.", options: opts) { $0.type("[", options: $1) } == "[|].")
    #expect(run("[|]", options: opts) { $0.type("[", options: $1) } == "[[|]]")
    #expect(run("(|)", options: opts) { $0.type(")", options: $1) } == "()|")
    #expect(run("|", options: opts) { $0.type("`", options: $1) } == "`|`")
    #expect(run("``|", options: opts) { $0.type("`", options: $1) } == "```|")
    #expect(run("|", options: EditOptions(autoPair: false)) { $0.type("(", options: $1) } == "(|")
}

@Test func typingWrapsTheSelection() {
    #expect(run("«word»", options: opts) { $0.type("*", options: $1) } == "*«word»*")
    #expect(run("«word»", options: opts) { $0.type("(", options: $1) } == "(«word»)")
    #expect(run("«word»", options: opts) { $0.type("x", options: $1) } == "x|")
}

@Test func pipesInTableCellsAreEscaped() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |"
    #expect(runTable(t) { $0.type("|", options: $1) } == "| a | b |\n| - | - |\n| c\\|‸ | d |")
    // Outside tables, a pipe is a pipe.
    #expect(runTable("a‸") { $0.type("|", options: $1) } == "a|‸")
}

// MARK: - Tab

@Test func tabIndentsListItemsWithChildren() {
    #expect(run("- a|\n\t- b\n- c", options: opts) { $0.tab(options: $1) } == "\t- a|\n\t\t- b\n- c")
    #expect(run("- a\n\t- |b", options: opts) { $0.shiftTab(options: $1) } == "- a\n- |b")
    #expect(run("a|", options: opts) { $0.tab(options: $1) } == "a\t|")
    // An insertion at the anchor pushes it right, as in the Rust editor.
    #expect(run("«a\nb»", options: opts) { $0.tab(options: $1) } == "\t«a\n\tb»")
    #expect(run("> - a|", options: opts) { $0.tab(options: $1) } == "> \t- a|")
}

@Test func outdentWithSpaces() {
    let four = EditOptions(autoPair: true, indentUnit: "    ")
    #expect(run("      - a|", options: four) { $0.shiftTab(options: $1) } == "  - a|")
    #expect(run("- a|", options: four) { $0.tab(options: $1) } == "    - a|")
}

// MARK: - Tables

@Test func tableNavigation() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |"
    // Tab: the next cell's end; Shift-Tab: the previous cell's end.
    #expect(runTable(t) { $0.tab(options: $1) } == "| a | b |\n| - | - |\n| c | d‸ |")
    #expect(runTable("| a | b |\n| - | - |\n| c | d‸ |") { $0.shiftTab(options: $1) } == "| a | b |\n| - | - |\n| c‸ | d |")
    // Enter: the same column of the next row; on the last row, a new row.
    #expect(runTable("| a‸ | b |\n| - | - |\n| c | d |") { $0.newline(options: $1) } == "| a | b |\n| - | - |\n| c‸ | d |")
    // (An empty cell's caret position is after the space next to its pipe.)
    #expect(runTable(t) { $0.newline(options: $1) } == "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |")
    // Tab in the last cell: the next row's first cell (a new row here).
    #expect(runTable("| a | b |\n| - | - |\n| c | d‸ |") { $0.tab(options: $1) } == "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |")
}

@Test func tableRowsAndColumns() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |"
    #expect(runTable(t) { m, _ in m.tableAddRow() } == "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |")
    #expect(runTable(t) { m, _ in m.tableDeleteRow() } == "| a | b |\n| - | - |‸")
    #expect(runTable(t) { m, _ in m.tableAddColumn() } == "| a |     | b |\n| - | --- | - |\n| c | ‸    | d |")
    #expect(runTable(t) { m, _ in m.tableDeleteColumn() } == "| b |\n| - |\n| ‸d |")
    // The header and delimiter rows can't be deleted.
    #expect(runTable("| a‸ | b |\n| - | - |") { m, _ in m.tableDeleteRow() } == "| a‸ | b |\n| - | - |")
}

@Test func insertTable() {
    #expect(run("|", options: opts) { m, _ in m.insertTable() } == "| «Column 1» | Column 2 |\n| -------- | -------- |\n|          |          |\n")
}

// MARK: - Formatting

@Test func formattingToggles() {
    #expect(run("«word»", options: opts) { m, _ in m.bold() } == "**«word»**")
    #expect(run("**«word»**", options: opts) { m, _ in m.bold() } == "«word»")
    #expect(run("**wo|rd**", options: opts) { m, _ in m.bold() } == "wo|rd")
    #expect(run("|", options: opts) { m, _ in m.bold() } == "**|**")
    #expect(run("«x»", options: opts) { m, _ in m.inlineCode() } == "`«x»`")
    #expect(run("«x»", options: opts) { m, _ in m.highlight() } == "==«x»==")
}

@Test func links() {
    #expect(run("«https://a.b»", options: opts) { m, _ in m.insertLink() } == "[|](https://a.b)")
    #expect(run("«text»", options: opts) { m, _ in m.insertLink() } == "[text](|)")
    #expect(run("|", options: opts) { m, _ in m.insertLink() } == "[|]()")
}

@Test func headings() {
    #expect(run("Title|", options: opts) { m, _ in m.setHeading(2) } == "## Title|")
    #expect(run("## Title|", options: opts) { m, _ in m.setHeading(2) } == "Title|")
    #expect(run("## Title|", options: opts) { m, _ in m.setHeading(1) } == "# Title|")
    #expect(run("## Title|", options: opts) { m, _ in m.setHeading(0) } == "Title|")
    #expect(run("- item|", options: opts) { m, _ in m.setHeading(1) } == "- item|")
}

// MARK: - Tasks

@Test func toggleTask() {
    #expect(run("buy milk|", options: opts) { $0.toggleTask(options: $1) } == "- [ ] buy milk|")
    #expect(run("- buy milk|", options: opts) { $0.toggleTask(options: $1) } == "- [ ] buy milk|")
    // Tasks without dates are only checked; with dates they get a done date.
    #expect(run("- [ ] buy milk|", options: opts) { $0.toggleTask(options: $1) } == "- [x] buy milk|")
    #expect(run("- [ ] pay 📅 2026-11-20|", options: opts) { $0.toggleTask(options: $1) } == "- [x] pay 📅 2026-11-20 ✅ 2026-11-16|")
    #expect(run("- [x] pay 📅 2026-11-20 ✅ 2026-11-16|", options: opts) { $0.toggleTask(options: $1) } == "- [ ] pay 📅 2026-11-20|")
    #expect(run("- [ ] a|\n- [ ] b", options: opts) { $0.toggleTask(options: $1) } == "- [x] a|\n- [ ] b")
}

@Test func recurringTaskGetsItsNextOccurrence() {
    let r = run("- [ ] water 🔁 every week 📅 2026-11-16|", options: opts) { $0.toggleTask(options: $1) }
    #expect(r.hasPrefix("- [ ] water 🔁 every week 📅 2026-11-23\n- [x] water 🔁 every week 📅 2026-11-16 ✅ 2026-11-16"))
}

// MARK: - Lines

@Test func lineOperations() {
    #expect(run("a\nb|\nc", options: opts) { m, _ in m.moveLineUp() } == "b|\na\nc")
    #expect(run("a|\nb\nc", options: opts) { m, _ in m.moveLineDown() } == "b\na|\nc")
    #expect(run("a|\nb", options: opts) { m, _ in m.moveLineUp() } == "a|\nb")
    #expect(run("a|\nb", options: opts) { m, _ in m.duplicateLine() } == "a\na|\nb")
    #expect(run("a\nb|\nc", options: opts) { m, _ in m.deleteLine() } == "a\n|c")
    #expect(run("a\nb|", options: opts) { m, _ in m.deleteLine() } == "a|")
}

@Test func copyWithoutSelectionCopiesTheLine() {
    let (t, s) = marked("one\ntw|o\nthree")
    #expect(TextModel(t, selection: s).copyText == "two\n")
}

@Test func pasteURLOverSelectionMakesALink() {
    #expect(run("«site»", options: opts) { m, _ in m.paste("https://example.com") } == "[site](https://example.com)|")
    #expect(run("«site»", options: opts) { m, _ in m.paste("https://example.com", plain: true) } == "https://example.com|")
    #expect(run("|", options: opts) { m, _ in m.paste("a\r\nb") } == "a\nb|")
}

@Test func caseChanges() {
    #expect(run("«hello world»", options: opts) { m, _ in m.changeCase(.upper) } == "«HELLO WORLD»")
    #expect(run("he|llo", options: opts) { m, _ in m.changeCase(.capitalize) } == "He|llo")
    #expect(run("«ONE-two three»", options: opts) { m, _ in m.changeCase(.capitalize) } == "«One-Two Three»")
}

@Test func offsetsShiftThroughEdits() {
    let edits = [TextEdit(0..<0, "\t"), TextEdit(10..<10, "\t")]
    #expect(mapOffset(5, through: edits) == 6)
    #expect(mapOffset(12, through: edits) == 14)
    let del = [TextEdit(2..<4, "")]
    #expect(mapOffset(6, through: del) == 4)
    #expect(mapOffset(3, through: del) == 2)
}
