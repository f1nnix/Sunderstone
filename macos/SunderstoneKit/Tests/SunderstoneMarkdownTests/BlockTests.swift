import SunderstoneMarkdown
import Testing

// Ported from crates/markdown/src/parse/tests.rs: lines and blocks.

@Test func emptyAndTrailingNewline() {
    var d = doc("")
    #expect(d.lines.count == 1)
    #expect(d.lines[0].kind == .blank)
    #expect(d.lines[0].range == 0..<0)
    d = doc("a\n")
    #expect(d.lines.count == 2)
    #expect(d.lines[1].range == 2..<2)
    #expect(d.lines[1].kind == .blank)
    d = doc("a\n\n  \nb")
    #expect(d.lines.count == 4)
    #expect(d.lines[2].kind == .blank)
    #expect(d.lines[3].kind == .paragraph)
    #expect(d.lines[3].content == 6..<7)
}

@Test func crlfLines() {
    let t = "# Title\r\n- item\r\n"
    let d = doc(t)
    #expect(d.lines[0].kind.heading?.level == 1)
    #expect(slice(t, d.lines[0].content) == "Title")
    // The line range keeps the `\r`; content and markers stop before it.
    #expect(d.lines[0].range == 0..<8)
    #expect(slice(t, d.lines[1].content) == "item")
}

@Test func frontmatter() {
    let t = "---\ntags:\n  - sunderstone\ntitle: Hello: world\nempty:\n# comment\n---\n# Body"
    var d = doc(t)
    #expect(d.lines[0].kind == .frontmatterFence)
    #expect(d.lines[6].kind == .frontmatterFence)
    let f1 = d.lines[1].kind.frontmatter
    #expect(f1?.key.map { slice(t, $0) } == "tags")
    #expect(f1?.value == nil && f1?.item == nil)
    let f2 = d.lines[2].kind.frontmatter
    #expect(f2 != nil && f2?.key == nil)
    #expect(f2?.item.map { slice(t, $0) } == "sunderstone")
    let f3 = d.lines[3].kind.frontmatter
    #expect(f3?.key.map { slice(t, $0) } == "title")
    #expect(f3?.value.map { slice(t, $0) } == "Hello: world")
    let f4 = d.lines[4].kind.frontmatter
    #expect(f4?.key.map { slice(t, $0) } == "empty")
    #expect(f4 != nil && f4?.value == nil)
    #expect(d.lines[5].kind == .frontmatter(key: nil, value: nil, item: nil))
    #expect(d.blocks[0].kind == .frontmatter)
    #expect(d.blocks[0].lines == 0..<7)
    for l in d.lines[..<7] {
        #expect(l.block == 0)
        #expect(l.inlines.isEmpty)
    }
    #expect(d.lines[7].kind.heading != nil)

    // `...` closes, trailing spaces allowed
    d = doc("---  \na: 1\n...\nx")
    #expect(d.lines[2].kind == .frontmatterFence)
    // no closing fence → not frontmatter
    d = doc("---\na: 1\nb")
    #expect(d.lines[0].kind == .hr)
    #expect(d.lines[1].kind == .paragraph)
    #expect(d.blocks.isEmpty)
    // only at the very first line
    d = doc("x\n---\na: 1\n---")
    #expect(d.lines[1].kind == .hr)
}

private struct H: Equatable {
    var level: Int
    var marker: String
    var closing: String?
    var content: String
    init(_ level: Int, _ marker: String, _ closing: String?, _ content: String) {
        self.level = level
        self.marker = marker
        self.closing = closing
        self.content = content
    }
}

@Test func headings() {
    let t = "# One\n###### Six\n####### seven\n#tag\n#\n## Title ##\n### Title ###   \n# C#\n## ##\n   # spaced"
    let d = doc(t)
    func h(_ i: Int) -> H? {
        guard let x = d.lines[i].kind.heading else { return nil }
        return H(x.level, slice(t, x.marker), x.closing.map { slice(t, $0) }, slice(t, d.lines[i].content))
    }
    #expect(h(0) == H(1, "# ", nil, "One"))
    #expect(h(1) == H(6, "###### ", nil, "Six"))
    #expect(h(2) == nil)
    #expect(h(3) == nil)
    #expect(h(4) == H(1, "#", nil, ""))
    #expect(h(5) == H(2, "## ", " ##", "Title"))
    #expect(h(6) == H(3, "### ", " ###", "Title"))
    #expect(h(7) == H(1, "# ", nil, "C#"))
    #expect(h(8) == H(2, "## ", "##", ""))
    #expect(h(9) == H(1, "# ", nil, "spaced"))
    // inline content in headings
    let t2 = "## Q4 **bold** #project/active"
    let d2 = doc(t2)
    #expect(d2.lines[0].inlines.map(\.kind) == [.strong, .tag])
}

@Test func thematicBreaks() {
    for hr in ["---", "***", "___", "* * *", "- - -", "   ----", "_____ ", "*\t*\t*"] {
        #expect(doc(hr).lines[0].kind == .hr, "\(hr.debugDescription)")
    }
    for not in ["--", "    ---", "-*-", "--- a", "**"] {
        #expect(doc(not).lines[0].kind != .hr, "\(not.debugDescription)")
    }
    // no setext headings
    var d = doc("Setext heading\n--------------")
    #expect(d.lines[0].kind == .paragraph)
    #expect(d.lines[1].kind == .hr)
    d = doc("Text\n===")
    #expect(d.lines[1].kind == .paragraph)
    let hr = doc("---")
    #expect(hr.lines[0].content == 3..<3)
}

@Test func listItems() {
    let t = "- one\n* two\n+ three\n12. twelve\n3) three\n-\n- \n-no\n1.5 apples\n2026-11-11"
    let d = doc(t)
    func m(_ i: Int) -> ListMarker? { d.lines[i].list }
    #expect(m(0).map { slice(t, $0.marker) } == "-")
    #expect(slice(t, d.lines[0].content) == "one")
    #expect(m(1).map { slice(t, $0.marker) } == "*")
    #expect(m(2).map { slice(t, $0.marker) } == "+")
    #expect(m(3)?.ordered == 12)
    #expect(m(3).map { slice(t, $0.marker) } == "12.")
    #expect(m(4)?.ordered == 3)
    #expect(m(4).map { slice(t, $0.marker) } == "3)")
    #expect(m(5) != nil && d.lines[5].content.isEmpty)
    #expect(m(6) != nil && d.lines[6].content.isEmpty)
    for i in 7..<10 {
        #expect(d.lines[i].kind == .paragraph, "\(i)")
    }
    #expect(doc("1234567890. x").lines[0].list == nil)
    #expect(doc("123456789. x").lines[0].list?.ordered == 123_456_789)
}

@Test func taskBoxes() {
    let t = "- [ ] todo\n- [x] done\n- [/] doing\n- [-] cancelled\n- [x]no\n- [ ]\n- [✓] unicode"
    let d = doc(t)
    func task(_ i: Int) -> TaskBox? { d.lines[i].list?.task }
    let tb = task(0)!
    #expect(tb.state == " ")
    #expect(!tb.isChecked)
    #expect(slice(t, tb.range) == "[ ]")
    #expect(slice(t, d.lines[0].content) == "todo")
    #expect(d.lines[0].list.map { slice(t, $0.prefix) } == "- [ ] ")
    #expect(task(1)!.isChecked)
    #expect(task(2)?.state == "/")
    #expect(task(3)?.state == "-")
    #expect(task(4) == nil)
    #expect(slice(t, d.lines[4].content) == "[x]no")
    #expect(task(5)?.state == " ")
    #expect(d.lines[5].content.isEmpty)
    #expect(task(6)?.state == "✓")
    #expect(slice(t, d.lines[6].content) == "unicode")
}

@Test func listLevels() {
    let t =
        "1. First\n2. Second\n   - Nested bullet\n     - Deeper\n3. Third\n- [ ] a\n\t- [ ] tab\n\t\t- deeper tab\n  - two\n- top"
    let d = doc(t)
    let lv = d.lines.map { $0.list!.level }
    #expect(lv == [0, 0, 1, 2, 0, 0, 1, 2, 1, 0])
    let m = d.lines[2].list!
    #expect(slice(t, m.indent) == "   ")
    #expect(slice(t, m.prefix) == "   - ")
    #expect(d.lines[2].indentLevel == 0)
}

@Test func continuationLines() {
    let t =
        "- item\n  continued *text*\n\n  after blank\n    - nested\n      deep text\n  back to one\nplain\n  not continuation"
    var d = doc(t)
    #expect(d.lines[1].kind == .paragraph)
    #expect(d.lines[1].indentLevel == 1)
    #expect(slice(t, d.lines[1].content) == "continued *text*")
    #expect(d.lines[1].inlines[0].kind == .emphasis)
    #expect(d.lines[3].indentLevel == 1, "context survives blank lines")
    #expect(d.lines[4].list?.level == 1)
    #expect(d.lines[5].indentLevel == 2)
    #expect(d.lines[6].indentLevel == 1)
    #expect(d.lines[7].indentLevel == 0)
    #expect(d.lines[8].indentLevel == 0, "list context ended by `plain`")
    #expect(slice(t, d.lines[8].content) == "  not continuation")
    // a single space doesn't make a continuation
    d = doc("- a\n b")
    #expect(d.lines[1].indentLevel == 0)
}

@Test func codeFences() {
    let t = "```Rust ignore\nlet x = **1**;\n```\n~~~\n# not heading\n~~~~\nafter"
    var d = doc(t)
    #expect(d.lines[0].kind == .codeFence(open: true, lang: "rust"))
    #expect(d.lines[1].kind == .code)
    #expect(d.lines[1].inlines.isEmpty)
    #expect(d.lines[1].content == d.lines[1].range.upperBound..<d.lines[1].range.upperBound)
    #expect(d.lines[2].kind == .codeFence(open: false, lang: ""))
    #expect(d.blocks[0].kind == .code(lang: "rust", closed: true))
    #expect(d.blocks[0].lines == 0..<3)
    #expect(d.lines[4].kind == .code)
    #expect(d.lines[5].kind == .codeFence(open: false, lang: ""))
    #expect(d.blocks[1].kind == .code(lang: "", closed: true))
    #expect(d.lines[6].kind == .paragraph)
    #expect(d.lines[6].block == nil)

    // closing fence must be same char and at least as long
    d = doc("````\n```\n~~~~\n````")
    #expect(d.lines[1].kind == .code)
    #expect(d.lines[2].kind == .code)
    #expect(d.lines[3].kind.isClosingFence)
    // unclosed runs to EOF
    d = doc("text\n```py\nprint(1)\n\n- x")
    #expect(d.blocks[0].kind == .code(lang: "py", closed: false))
    #expect(d.blocks[0].lines == 1..<5)
    #expect(d.lines[4].kind == .code)
    // nested in a list (indented)
    d = doc("- item\n    ```js\n    x\n    ```\n  more")
    #expect(d.lines[1].kind.isOpeningFence)
    #expect(d.lines[4].indentLevel == 1)
    // backtick info string containing a backtick is not a fence
    #expect(doc("```a`b```").lines[0].kind == .paragraph)
    #expect(doc("``not").lines[0].kind == .paragraph)
}

@Test func displayMath() {
    var t = "$$ x^2 $$\n$$\n\\int_0^1\nf(x)\n$$\nafter"
    var d = doc(t)
    #expect(d.lines[0].kind.tex.map { slice(t, $0) } == "x^2")
    #expect(d.blocks[0].kind == .math(tex: "x^2"))
    #expect(d.blocks[0].lines == 0..<1)
    #expect(d.lines[1].kind == .mathFence)
    #expect(d.lines[2].kind.tex.map { slice(t, $0) } == "\\int_0^1")
    #expect(d.lines[4].kind == .mathFence)
    #expect(d.blocks[1].kind == .math(tex: "\\int_0^1\nf(x)"))
    #expect(d.blocks[1].lines == 1..<5)
    #expect(d.lines[5].kind == .paragraph)

    // closing line with TeX before the `$$`
    t = "$$\na +\nb $$"
    d = doc(t)
    #expect(d.lines[2].kind.tex.map { slice(t, $0) } == "b")
    #expect(d.blocks[0].kind == .math(tex: "a +\nb"))
    // unclosed → paragraph
    d = doc("$$\nx = 1\n\ntext")
    #expect(d.lines[0].kind == .paragraph)
    #expect(d.lines[1].kind == .paragraph)
    #expect(d.blocks.isEmpty)
}

@Test func blockComments() {
    let t = "%%\nA block comment.\n%%\n%% opening text\nmiddle\nend %%\nVisible %%inline%% text"
    var d = doc(t)
    #expect(d.lines[0].kind == .commentFence)
    #expect(d.lines[1].kind == .comment)
    #expect(d.lines[2].kind == .commentFence)
    #expect(d.lines[3].kind == .comment)
    #expect(d.lines[5].kind == .comment)
    #expect(d.blocks.count == 2)
    #expect(d.blocks.allSatisfy { $0.kind == .comment })
    #expect(d.blocks[1].lines == 3..<6)
    #expect(d.lines[6].kind == .paragraph)
    #expect(d.lines[6].inlines[0].kind == .comment)
    // unclosed → plain paragraphs
    d = doc("%% never closed\nnext")
    #expect(d.lines[0].kind == .paragraph)
    #expect(d.lines[0].inlines.isEmpty)
    // same-line closing → inline comment, not a block
    d = doc("%%inline%%\nx\n%%")
    #expect(d.lines[0].kind == .paragraph)
    #expect(d.lines[0].inlines[0].kind == .comment)
}

@Test func tables() {
    var t =
        "| Feature | Status | Priority |\n| :------ | :----: | -------: |\n| **Tables** | ✅ | 2 |\n| [[Formatting]] | 🚧 | 3 |\nafter"
    var d = doc(t)
    let r0 = d.lines[0].kind.tableRow!
    #expect(r0.header)
    #expect(r0.cells.map { slice(t, $0) } == ["Feature", "Status", "Priority"])
    #expect(r0.pipes.count == 4)
    #expect(slice(t, d.lines[0].content) == "Feature | Status | Priority")
    #expect(d.lines[1].kind == .tableDelimiter)
    #expect(d.blocks[0].kind == .table(aligns: [.left, .center, .right]))
    #expect(d.blocks[0].lines == 0..<4)
    let r2 = d.lines[2].kind.tableRow!
    #expect(!r2.header)
    #expect(slice(t, r2.cells[1]) == "✅")
    #expect(d.lines[2].inlines[0].kind == .strong)
    #expect(d.lines[3].inlines[0].kind.isWikiLink)
    #expect(d.lines[4].kind == .paragraph)
    #expect(d.lines[4].block == nil)

    // no outer pipes, default alignment
    t = "Name | Value\n--- | ---\nalpha | 1\n\nbeta | 2"
    d = doc(t)
    let r = d.lines[0].kind.tableRow!
    #expect(r.cells.map { slice(t, $0) } == ["Name", "Value"])
    #expect(r.pipes.count == 1)
    #expect(d.blocks[0].kind == .table(aligns: [.default, .default]))
    #expect(d.blocks[0].lines == 0..<3)
    #expect(d.lines[4].kind == .paragraph)
}

@Test func tableEscapedPipesAndEmptyCells() {
    let t = "| a \\| b | [[Note\\|alias]] |\n|---|---|\n| | x |\n||y|"
    let d = doc(t)
    let r0 = d.lines[0].kind.tableRow!
    #expect(r0.cells.count == 2)
    #expect(slice(t, r0.cells[0]) == "a \\| b")
    #expect(r0.pipes.count == 3)
    let inl = d.lines[0].inlines
    #expect(inl[0].kind == .escape)
    #expect(slice(t, inl[0].content) == "|")
    let wl = inl.first { $0.kind.isWikiLink }!
    #expect(wl.kind == .wikiLink(target: "Note", heading: nil, embed: false))
    #expect(slice(t, wl.content) == "alias")
    // `| |` → empty cell one unit after the pipe; `||` → right after the pipe
    let r2 = d.lines[2].kind.tableRow!
    #expect(r2.cells[0] == r2.pipes[0].upperBound + 1..<r2.pipes[0].upperBound + 1)
    let r3 = d.lines[3].kind.tableRow!
    #expect(r3.cells[0] == r3.pipes[0].upperBound..<r3.pipes[0].upperBound)
    #expect(slice(t, r3.cells[1]) == "y")
}

@Test func tableRequirements() {
    // column count mismatch → not a table
    let d = doc("| a | b |\n|---|\n| c | d |")
    #expect(d.blocks.isEmpty)
    #expect(d.lines[0].kind == .paragraph)
    // delimiter row needs dashes and a pipe
    #expect(doc("a | b\n:: | ::").blocks.isEmpty)
    #expect(doc("| a |\n---").blocks.isEmpty)
    #expect(doc("| a |\n|---|").blocks.count == 1)
    // header without a pipe is not a table
    #expect(doc("a\n|---|").blocks.isEmpty)
}

@Test func quotes() {
    let t =
        "> A quote with *emphasis*.\n> It spans two lines.\n>> nested\n> > also nested\n>\n> - item\n>   cont\n> # Heading\n> ```js\n> # code\n> ```\nafter"
    var d = doc(t)
    #expect(d.blocks[0].kind == .quote)
    #expect(d.blocks[0].lines == 0..<11)
    for l in d.lines[..<11] {
        #expect(l.block == 0)
        #expect(l.quote != nil)
    }
    let q = d.lines[0].quote!
    #expect(q.depth == 1)
    #expect(slice(t, q.range) == "> ")
    #expect(slice(t, d.lines[0].content) == "A quote with *emphasis*.")
    #expect(d.lines[0].inlines[0].kind == .emphasis)
    #expect(d.lines[2].quote?.depth == 2)
    #expect(d.lines[2].quote.map { slice(t, $0.range) } == ">> ")
    #expect(d.lines[3].quote?.depth == 2)
    #expect(d.lines[4].kind == .blank)
    #expect(d.lines[5].kind == .listItem)
    #expect(d.lines[5].list.map { slice(t, $0.prefix) } == "- ")
    #expect(d.lines[6].indentLevel == 1)
    #expect(d.lines[7].kind.heading?.level == 1)
    #expect(d.lines[8].kind == .codeFence(open: true, lang: "js"))
    #expect(d.lines[9].kind == .code)
    #expect(d.lines[10].kind.isClosingFence)
    #expect(d.lines[11].quote == nil)
    #expect(d.blocks.count == 1, "code inside a quote has no block of its own")
    // a blank line ends the run (no lazy continuation)
    d = doc("> a\n\n> b\nlazy")
    #expect(d.blocks.count == 2)
    #expect(d.lines[3].quote == nil)
    // tables / math are not recognised in quotes
    d = doc("> | a |\n> |---|\n> $$\n> x\n> $$")
    #expect(d.lines.allSatisfy { $0.kind == .paragraph })
}

@Test func callouts() {
    let t =
        "> [!TIP] Live preview\n> Callouts support **Markdown**.\n> > [!note]\n> > A nested note.\n> back\n\n> [!warning]- Folded by default\n> hidden\n\n> [!info]+\n\n> [!bad type] x"
    let d = doc(t)
    let c0 = d.lines[0].kind.callout!
    #expect(c0.callout == "tip")
    #expect(c0.fold == nil)
    #expect(slice(t, c0.marker) == "[!TIP] ")
    #expect(slice(t, c0.title) == "Live preview")
    #expect(d.blocks[0].kind == .callout(callout: "tip", fold: nil))
    #expect(d.blocks[0].lines == 0..<5)
    #expect(d.lines[1].inlines[0].kind == .strong)
    // nested callout header + its own block; lines still point at the outer block
    let c2 = d.lines[2].kind.callout!
    #expect(c2.callout == "note")
    #expect(c2.title.isEmpty)
    #expect(d.lines[2].block == 0)
    #expect(d.blocks[1].kind == .callout(callout: "note", fold: nil))
    #expect(d.blocks[1].lines == 2..<4)
    #expect(d.lines[4].kind == .paragraph)

    let c6 = d.lines[6].kind.callout!
    #expect(c6.callout == "warning" && c6.fold == "-")
    #expect(slice(t, c6.marker) == "[!warning]- ")
    #expect(slice(t, c6.title) == "Folded by default")
    #expect(d.blocks[2].kind == .callout(callout: "warning", fold: "-"))

    let c9 = d.lines[9].kind.callout!
    #expect(c9.fold == "+")
    #expect(c9.title == d.lines[9].range.upperBound..<d.lines[9].range.upperBound)
    #expect(d.lines[11].kind == .paragraph)
    #expect(d.blocks[4].kind == .quote)
}

@Test func embeds() {
    let t =
        "![[sunderstone-logo.png|160]]\n  ![[img.png|300x200]]  \n![[Tables#Tables]]\n![alt|300](my%20pic.png)\n![alt](https://x.com/a%20b.png \"t\")\n![[a]] and text\n![x](y) ![z](w)"
    var d = doc(t)
    #expect(d.lines[0].kind == .embed(target: "sunderstone-logo.png", width: 160, height: nil, wiki: true))
    if case .wikiLink(_, _, true) = d.lines[0].inlines[0].kind {} else { Issue.record("not an embed wikilink") }
    #expect(d.lines[1].kind == .embed(target: "img.png", width: 300, height: 200, wiki: true))
    #expect(slice(t, d.lines[1].content) == "![[img.png|300x200]]")
    #expect(d.lines[2].kind == .embed(target: "Tables", width: nil, height: nil, wiki: true))
    #expect(d.lines[3].kind == .embed(target: "my pic.png", width: 300, height: nil, wiki: false))
    #expect(d.lines[3].inlines[0].kind.isImage)
    #expect(d.lines[4].kind == .embed(target: "https://x.com/a%20b.png", width: nil, height: nil, wiki: false))
    #expect(d.lines[5].kind == .paragraph)
    #expect(d.lines[6].kind == .paragraph)
    // embeds inside callouts
    d = doc("> [!info] Embedding\n> ![[Tables#Tables]]")
    #expect(d.lines[1].kind.isEmbed)
    #expect(d.lines[1].block == 0)
}

@Test func footnoteDefinitions() {
    let t = "[^1]: Footnotes are *styled*.\n[^long-name]:x\n[^]: no\n[^a b]: no"
    let d = doc(t)
    #expect(d.lines[0].kind.footnoteLabel.map { slice(t, $0) } == "[^1]: ")
    #expect(slice(t, d.lines[0].content) == "Footnotes are *styled*.")
    #expect(d.lines[0].inlines[0].kind == .emphasis)
    #expect(d.lines[1].kind.footnoteLabel.map { slice(t, $0) } == "[^long-name]:")
    #expect(d.lines[2].kind == .paragraph)
    #expect(d.lines[3].kind == .paragraph)
}

/// Rust `utf8_offsets`, with the same text.
@Test func nonASCIIOffsets() {
    let t = "# Привет **мир** 🎉 #тег\n| Имя | Эмодзи |\n|---|---|\n| Ёж | 🦔 |\n- [ ] задача ==важно=="
    let d = doc(t)
    #expect(slice(t, d.lines[0].content) == "Привет **мир** 🎉 #тег")
    let inl = d.lines[0].inlines
    #expect(inl[0].kind == .strong)
    #expect(slice(t, inl[0].content) == "мир")
    #expect(inl[1].kind == .tag)
    #expect(slice(t, inl[1].range) == "#тег")
    let r3 = d.lines[3].kind.tableRow!
    #expect(slice(t, r3.cells[0]) == "Ёж")
    #expect(slice(t, r3.cells[1]) == "🦔")
    #expect(slice(t, d.lines[4].content) == "задача ==важно==")
    #expect(d.lines[4].inlines[0].kind == .highlight)
    #expect(slice(t, d.lines[4].inlines[0].content) == "важно")
}
