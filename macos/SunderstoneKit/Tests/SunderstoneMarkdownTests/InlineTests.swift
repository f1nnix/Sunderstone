import SunderstoneMarkdown
import Testing

// Ported from crates/markdown/src/parse/tests.rs: inlines.

@Test func codeSpans() {
    var t = "Use `let x = 42` for code"
    #expect(spans(t) == [Span(.code, "`let x = 42`", "let x = 42")])
    #expect(marks(t, 0) == ["`", "`"])
    t = "``code with ` backtick``"
    #expect(spans(t)[0].content == "code with ` backtick")
    t = "`` `a` ``"
    #expect(spans(t)[0].content == "`a`")
    #expect(marks(t, 0) == ["`` ", " ``"])
    #expect(spans("` `")[0].content == " ")
    #expect(spans("`unclosed").isEmpty)
    #expect(spans("``a`").isEmpty)
    // code wins over everything inside it
    #expect(kindsOf("`**a** [[b]] #c`") == [.code])
    // escaped backtick can't open
    #expect(kindsOf("\\`a`") == [.escape])
}

@Test func escapes() {
    let t = "Escaped: \\*not italic\\*."
    let sp = spans(t)
    #expect(sp.count == 2)
    #expect(sp.allSatisfy { $0.kind == .escape && $0.content == "*" })
    #expect(marks(t, 0) == ["\\"])
    #expect(spans("a\\\\b")[0].content == "\\")
    #expect(spans("\\a").isEmpty)
    #expect(kindsOf("\\#notag \\[[x]]") == [.escape, .escape])
}

@Test func commentsAndMath() {
    #expect(spans("Visible %%hidden%% text") == [Span(.comment, "%%hidden%%", "hidden")])
    #expect(spans("%%unclosed").isEmpty)
    let t = "Inline $\\sqrt{a^2+b^2}$ and"
    #expect(spans(t) == [Span(.math, "$\\sqrt{a^2+b^2}$", "\\sqrt{a^2+b^2}")])
    #expect(spans("$5 and $10").isEmpty)
    #expect(spans("$x$1").isEmpty)
    #expect(spans("$ x$").isEmpty)
    #expect(spans("$x $").isEmpty)
    #expect(spans("$$x$$").isEmpty)
    #expect(spans("$a\\$b$")[0].content == "a\\$b")
    #expect(spans("$a$ and $b$").count == 2)
    #expect(kindsOf("$*a*$ *b*") == [.math, .emphasis])
}

@Test func wikilinks() {
    var t = "see [[Formatting]] now"
    var sp = spans(t)
    #expect(sp[0].kind == .wikiLink(target: "Formatting", heading: nil, embed: false))
    #expect(sp[0].content == "Formatting")
    #expect(marks(t, 0) == ["[[", "]]"])
    t = "[[Tables|table showcase]]"
    #expect(spans(t)[0].content == "table showcase")
    #expect(marks(t, 0) == ["[[Tables|", "]]"])
    t = "[[Formatting#Inline code]]"
    #expect(spans(t)[0].kind == .wikiLink(target: "Formatting", heading: "Inline code", embed: false))
    #expect(spans(t)[0].content == "Formatting#Inline code")
    t = "[[Note#Head|Alias]]"
    #expect(spans(t)[0].kind == .wikiLink(target: "Note", heading: "Head", embed: false))
    #expect(spans(t)[0].content == "Alias")
    t = "see ![[img.png|160]] here"
    #expect(spans(t)[0].kind == .wikiLink(target: "img.png", heading: nil, embed: true))
    #expect(marks(t, 0) == ["![[img.png|", "]]"])
    t = "[[a [[b]]"
    sp = spans(t)
    #expect(sp.count == 1)
    #expect(sp[0].text == "[[b]]")
    #expect(spans("[[unclosed").isEmpty)
    #expect(spans("[[]]").isEmpty)
    #expect(kindsOf("[[*not emphasis*]]").count == 1)
}

@Test func linksAndImages() {
    var t = "[Obsidian help](https://help.obsidian.md) x"
    var sp = spans(t)
    #expect(sp[0].kind == .link(url: "https://help.obsidian.md"))
    #expect(sp[0].content == "Obsidian help")
    #expect(sp.count == 1, "no bare URL inside the link destination")
    #expect(marks(t, 0) == ["[", "](https://help.obsidian.md)"])
    #expect(spans("[t](<a b> \"title\")")[0].kind == .link(url: "a b"))
    #expect(spans("[t](u \"title\")")[0].kind == .link(url: "u"))
    #expect(spans("[t](u 'title')")[0].kind == .link(url: "u"))
    #expect(spans("[t](a(b)c)")[0].kind == .link(url: "a(b)c"))
    #expect(spans("[a [b] c](u)")[0].content == "a [b] c")
    #expect(spans("[](u)")[0].content == "")
    sp = spans("[**bold** link](u)")
    #expect(sp[0].kind == .link(url: "u"))
    #expect(sp[1].kind == .strong)
    #expect(sp[1].content == "bold")
    t = "an ![alt text](pic.png) image"
    #expect(spans(t)[0].kind == .image(url: "pic.png"))
    #expect(spans(t)[0].content == "alt text")
    #expect(marks(t, 0) == ["![", "](pic.png)"])
    #expect(spans("[not a link] (u)").isEmpty)
    #expect(spans("[x](u").isEmpty)
    #expect(spans("[x](a b)").isEmpty)
    #expect(kindsOf("[#t](u)") == [.link(url: "u")])
    // emphasis can't pair across the link boundary
    #expect(kindsOf("*a [b*](u)") == [.link(url: "u")])
    #expect(kindsOf("*[a](u)*") == [.emphasis, .link(url: "u")])
}

@Test func autolinksHtmlUrls() {
    #expect(spans("<https://apple.com>") == [Span(.autolink(url: "https://apple.com"), "<https://apple.com>", "https://apple.com")])
    #expect(spans("<me@example.com>")[0].kind == .autolink(url: "mailto:me@example.com"))
    #expect(marks("<me@example.com>", 0) == ["<", ">"])
    let sp = spans("H<sub>2</sub>O and <br/> <span class=\"a>b\">x</span> <!-- c -->")
    let html = sp.filter { $0.kind == .html }.map(\.text)
    #expect(html == ["<sub>", "</sub>", "<br/>", "<span class=\"a>b\">", "</span>", "<!-- c -->"])
    #expect(spans("a < b > c").isEmpty)
    #expect(spans("1 <2").isEmpty)
    let t = "see https://www.apple.com. and (https://en.wikipedia.org/wiki/Foo_(bar)) or (https://x.com)"
    let urls = spans(t).map(\.text)
    #expect(urls == ["https://www.apple.com", "https://en.wikipedia.org/wiki/Foo_(bar)", "https://x.com"])
    #expect(spans("http://a.b/c?d=1&e=2")[0].kind == .url(url: "http://a.b/c?d=1&e=2"))
    #expect(spans("xhttps://a.com").isEmpty)
    #expect(spans("https://").isEmpty)
    #expect(kindsOf("**https://a.com**") == [.strong, .url(url: "https://a.com")])
}

@Test func footnotesInline() {
    var t = "text[^1] more"
    #expect(spans(t) == [Span(.footnoteRef, "[^1]", "1")])
    #expect(marks(t, 0) == ["[^", "]"])
    t = "note^[inline *em*] end"
    let sp = spans(t)
    #expect(sp[0] == Span(.inlineFootnote, "^[inline *em*]", "inline *em*"))
    #expect(sp[1].kind == .emphasis)
    #expect(marks(t, 0) == ["^[", "]"])
    #expect(spans("[^ x]").isEmpty)
    #expect(spans("^[]").isEmpty)
}

@Test func tagsAndBlockIds() {
    var t = "Tags: #sunderstone #project/active #2026plan"
    #expect(spans(t).map(\.text) == ["#sunderstone", "#project/active", "#2026plan"])
    #expect(spans("#123 not a tag").isEmpty)
    #expect(spans("a#b C# x").isEmpty)
    #expect(spans("(#tag)")[0].text == "#tag")
    #expect(spans("#тег and #日本_語")[1].text == "#日本_語")
    #expect(kindsOf("https://a.com/#frag") == [.url(url: "https://a.com/#frag")])
    #expect(kindsOf("`#notag`") == [.code])
    #expect(spans("# x").isEmpty || doc("# x").lines[0].inlines.isEmpty)

    t = "This paragraph has a block id. ^para-1"
    #expect(spans(t) == [Span(.blockId, "^para-1", "^para-1")])
    #expect(spans("^abc")[0].kind == .blockId)
    #expect(spans("x ^abc  ")[0].text == "^abc")
    #expect(spans("E = mc^2").isEmpty)
    #expect(spans("a ^b c").isEmpty)
}

@Test func emphasisBasics() {
    #expect(spans("*a*") == [Span(.emphasis, "*a*", "a")])
    #expect(marks("*a*", 0) == ["*", "*"])
    #expect(spans("**a**") == [Span(.strong, "**a**", "a")])
    #expect(spans("__a__")[0].kind == .strong)
    #expect(spans("_a_")[0].kind == .emphasis)
    #expect(spans("~~s~~") == [Span(.strike, "~~s~~", "s")])
    #expect(spans("==h==") == [Span(.highlight, "==h==", "h")])
    #expect(spans("~s~").isEmpty)
    #expect(spans("~~~x~~~").isEmpty)
    #expect(spans("===x===").isEmpty)
    #expect(spans("a == b == c").isEmpty)
    #expect(spans("**a").isEmpty)
    #expect(spans("2 * 3 * 4").isEmpty)
}

@Test func emphasisEdgeCases() {
    // ***a*** → emphasis wrapping strong
    var sp = spans("***a***")
    #expect(sp[0] == Span(.emphasis, "***a***", "**a**"))
    #expect(sp[1] == Span(.strong, "**a**", "a"))
    // **a*b*c** → strong containing emphasis
    sp = spans("**a*b*c**")
    #expect(sp[0] == Span(.strong, "**a*b*c**", "a*b*c"))
    #expect(sp[1] == Span(.emphasis, "*b*", "b"))
    #expect(spans("snake_case_word").isEmpty)
    #expect(spans("*not emphasis *").isEmpty)
    #expect(spans("* not emphasis*").isEmpty)
    #expect(spans("a*b*c")[0].content == "b")
    #expect(spans("a_b_c").isEmpty)
    sp = spans("**bold with _italic inside_**")
    #expect(sp[0].kind == .strong)
    #expect(sp[1] == Span(.emphasis, "_italic inside_", "italic inside"))
    sp = spans("*a **b** c*")
    #expect(sp[0].kind == .emphasis)
    #expect(sp[1].kind == .strong)
    #expect(kindsOf("*a `*` b*") == [.emphasis, .code])
    #expect(kindsOf("**a ~~b~~ ==c==**") == [.strong, .strike, .highlight])
    // rule of 3
    #expect(spans("*a**b*")[0].text == "*a**b*")
    // mismatched counts leave literal leftovers
    #expect(spans("**a*")[0].text == "*a*")
    #expect(spans("*a**")[0].text == "*a*")
    let t =
        "**Bold**, *italic*, ***bold italic***, ~~strikethrough~~, ==highlight==, ==🟢green highlight== and __underscored bold__."
    #expect(kindsOf(t) == [.strong, .emphasis, .emphasis, .strong, .strike, .highlight, .highlight, .strong])
}

@Test func inlinePrecedence() {
    // comments hide everything inside
    #expect(kindsOf("%%**a** [[b]]%%") == [.comment])
    // math before wikilinks
    #expect(kindsOf("$[[a]]$") == [.math])
    // wikilinks before tags and emphasis
    #expect(kindsOf("[[#h|*x*]]").count == 1)
    // autolink before html
    #expect(kindsOf("<http://a.b>")[0].isAutolink)
    // nothing on lines without trigger characters
    #expect(spans("just plain words here").isEmpty)
}
