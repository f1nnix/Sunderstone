//! Port of `InlineTests.swift`: inlines.

use sunderstone_markdown::InlineKind;

use crate::support::*;

#[test]
fn code_spans() {
    let mut t = "Use `let x = 42` for code";
    assert_eq!(spans(t), [span(InlineKind::Code, "`let x = 42`", "let x = 42")]);
    assert_eq!(marks(t, 0), ["`", "`"]);
    t = "``code with ` backtick``";
    assert_eq!(spans(t)[0].content, "code with ` backtick");
    t = "`` `a` ``";
    assert_eq!(spans(t)[0].content, "`a`");
    assert_eq!(marks(t, 0), ["`` ", " ``"]);
    assert_eq!(spans("` `")[0].content, " ");
    assert!(spans("`unclosed").is_empty());
    assert!(spans("``a`").is_empty());
    // code wins over everything inside it
    assert_eq!(kinds_of("`**a** [[b]] #c`"), [InlineKind::Code]);
    // escaped backtick can't open
    assert_eq!(kinds_of("\\`a`"), [InlineKind::Escape]);
}

#[test]
fn escapes() {
    let t = "Escaped: \\*not italic\\*.";
    let sp = spans(t);
    assert_eq!(sp.len(), 2);
    assert!(sp.iter().all(|s| s.kind == InlineKind::Escape && s.content == "*"));
    assert_eq!(marks(t, 0), ["\\"]);
    assert_eq!(spans("a\\\\b")[0].content, "\\");
    assert!(spans("\\a").is_empty());
    assert_eq!(kinds_of("\\#notag \\[[x]]"), [InlineKind::Escape, InlineKind::Escape]);
}

#[test]
fn comments_and_math() {
    assert_eq!(spans("Visible %%hidden%% text"), [span(InlineKind::Comment, "%%hidden%%", "hidden")]);
    assert!(spans("%%unclosed").is_empty());
    let t = "Inline $\\sqrt{a^2+b^2}$ and";
    assert_eq!(spans(t), [span(InlineKind::Math, "$\\sqrt{a^2+b^2}$", "\\sqrt{a^2+b^2}")]);
    assert!(spans("$5 and $10").is_empty());
    assert!(spans("$x$1").is_empty());
    assert!(spans("$ x$").is_empty());
    assert!(spans("$x $").is_empty());
    assert!(spans("$$x$$").is_empty());
    assert_eq!(spans("$a\\$b$")[0].content, "a\\$b");
    assert_eq!(spans("$a$ and $b$").len(), 2);
    assert_eq!(kinds_of("$*a*$ *b*"), [InlineKind::Math, InlineKind::Emphasis]);
}

#[test]
fn wikilinks() {
    let mut t = "see [[Formatting]] now";
    let mut sp = spans(t);
    assert_eq!(sp[0].kind, wiki("Formatting", None, false));
    assert_eq!(sp[0].content, "Formatting");
    assert_eq!(marks(t, 0), ["[[", "]]"]);
    t = "[[Tables|table showcase]]";
    assert_eq!(spans(t)[0].content, "table showcase");
    assert_eq!(marks(t, 0), ["[[Tables|", "]]"]);
    t = "[[Formatting#Inline code]]";
    assert_eq!(spans(t)[0].kind, wiki("Formatting", Some("Inline code"), false));
    assert_eq!(spans(t)[0].content, "Formatting#Inline code");
    t = "[[Note#Head|Alias]]";
    assert_eq!(spans(t)[0].kind, wiki("Note", Some("Head"), false));
    assert_eq!(spans(t)[0].content, "Alias");
    t = "see ![[img.png|160]] here";
    assert_eq!(spans(t)[0].kind, wiki("img.png", None, true));
    assert_eq!(marks(t, 0), ["![[img.png|", "]]"]);
    t = "[[a [[b]]";
    sp = spans(t);
    assert_eq!(sp.len(), 1);
    assert_eq!(sp[0].text, "[[b]]");
    assert!(spans("[[unclosed").is_empty());
    assert!(spans("[[]]").is_empty());
    assert_eq!(kinds_of("[[*not emphasis*]]").len(), 1);
}

#[test]
fn links_and_images() {
    let mut t = "[Markdown help](https://docs.example.org) x";
    let mut sp = spans(t);
    assert_eq!(sp[0].kind, link("https://docs.example.org"));
    assert_eq!(sp[0].content, "Markdown help");
    assert_eq!(sp.len(), 1, "no bare URL inside the link destination");
    assert_eq!(marks(t, 0), ["[", "](https://docs.example.org)"]);
    assert_eq!(spans("[t](<a b> \"title\")")[0].kind, link("a b"));
    assert_eq!(spans("[t](u \"title\")")[0].kind, link("u"));
    assert_eq!(spans("[t](u 'title')")[0].kind, link("u"));
    assert_eq!(spans("[t](a(b)c)")[0].kind, link("a(b)c"));
    assert_eq!(spans("[a [b] c](u)")[0].content, "a [b] c");
    assert_eq!(spans("[](u)")[0].content, "");
    sp = spans("[**bold** link](u)");
    assert_eq!(sp[0].kind, link("u"));
    assert_eq!(sp[1].kind, InlineKind::Strong);
    assert_eq!(sp[1].content, "bold");
    t = "an ![alt text](pic.png) image";
    assert_eq!(spans(t)[0].kind, InlineKind::Image { url: "pic.png".into() });
    assert_eq!(spans(t)[0].content, "alt text");
    assert_eq!(marks(t, 0), ["![", "](pic.png)"]);
    assert!(spans("[not a link] (u)").is_empty());
    assert!(spans("[x](u").is_empty());
    assert!(spans("[x](a b)").is_empty());
    assert_eq!(kinds_of("[#t](u)"), [link("u")]);
    // emphasis can't pair across the link boundary
    assert_eq!(kinds_of("*a [b*](u)"), [link("u")]);
    assert_eq!(kinds_of("*[a](u)*"), [InlineKind::Emphasis, link("u")]);
}

#[test]
fn autolinks_html_urls() {
    assert_eq!(
        spans("<https://apple.com>"),
        [span(InlineKind::Autolink { url: "https://apple.com".into() }, "<https://apple.com>", "https://apple.com")]
    );
    assert_eq!(spans("<me@example.com>")[0].kind, InlineKind::Autolink { url: "mailto:me@example.com".into() });
    assert_eq!(marks("<me@example.com>", 0), ["<", ">"]);
    let sp = spans("H<sub>2</sub>O and <br/> <span class=\"a>b\">x</span> <!-- c -->");
    let html: Vec<&str> = sp.iter().filter(|s| s.kind == InlineKind::Html).map(|s| s.text.as_str()).collect();
    assert_eq!(html, ["<sub>", "</sub>", "<br/>", "<span class=\"a>b\">", "</span>", "<!-- c -->"]);
    assert!(spans("a < b > c").is_empty());
    assert!(spans("1 <2").is_empty());
    let t = "see https://www.apple.com. and (https://en.wikipedia.org/wiki/Foo_(bar)) or (https://x.com)";
    let urls: Vec<String> = spans(t).into_iter().map(|s| s.text).collect();
    assert_eq!(urls, ["https://www.apple.com", "https://en.wikipedia.org/wiki/Foo_(bar)", "https://x.com"]);
    assert_eq!(spans("http://a.b/c?d=1&e=2")[0].kind, url("http://a.b/c?d=1&e=2"));
    assert!(spans("xhttps://a.com").is_empty());
    assert!(spans("https://").is_empty());
    assert_eq!(kinds_of("**https://a.com**"), [InlineKind::Strong, url("https://a.com")]);
}

#[test]
fn footnotes_inline() {
    let mut t = "text[^1] more";
    assert_eq!(spans(t), [span(InlineKind::FootnoteRef, "[^1]", "1")]);
    assert_eq!(marks(t, 0), ["[^", "]"]);
    t = "note^[inline *em*] end";
    let sp = spans(t);
    assert_eq!(sp[0], span(InlineKind::InlineFootnote, "^[inline *em*]", "inline *em*"));
    assert_eq!(sp[1].kind, InlineKind::Emphasis);
    assert_eq!(marks(t, 0), ["^[", "]"]);
    assert!(spans("[^ x]").is_empty());
    assert!(spans("^[]").is_empty());
}

#[test]
fn tags_and_block_ids() {
    let mut t = "Tags: #sunderstone #project/active #2026plan";
    assert_eq!(spans(t).into_iter().map(|s| s.text).collect::<Vec<_>>(), ["#sunderstone", "#project/active", "#2026plan"]);
    assert!(spans("#123 not a tag").is_empty());
    assert!(spans("a#b C# x").is_empty());
    assert_eq!(spans("(#tag)")[0].text, "#tag");
    assert_eq!(spans("#тег and #日本_語")[1].text, "#日本_語");
    assert_eq!(kinds_of("https://a.com/#frag"), [url("https://a.com/#frag")]);
    assert_eq!(kinds_of("`#notag`"), [InlineKind::Code]);
    assert!(spans("# x").is_empty() || doc("# x").lines[0].inlines.is_empty());

    t = "This paragraph has a block id. ^para-1";
    assert_eq!(spans(t), [span(InlineKind::BlockId, "^para-1", "^para-1")]);
    assert_eq!(spans("^abc")[0].kind, InlineKind::BlockId);
    assert_eq!(spans("x ^abc  ")[0].text, "^abc");
    assert!(spans("E = mc^2").is_empty());
    assert!(spans("a ^b c").is_empty());
}

#[test]
fn emphasis_basics() {
    assert_eq!(spans("*a*"), [span(InlineKind::Emphasis, "*a*", "a")]);
    assert_eq!(marks("*a*", 0), ["*", "*"]);
    assert_eq!(spans("**a**"), [span(InlineKind::Strong, "**a**", "a")]);
    assert_eq!(spans("__a__")[0].kind, InlineKind::Strong);
    assert_eq!(spans("_a_")[0].kind, InlineKind::Emphasis);
    assert_eq!(spans("~~s~~"), [span(InlineKind::Strike, "~~s~~", "s")]);
    assert_eq!(spans("==h=="), [span(InlineKind::Highlight, "==h==", "h")]);
    assert!(spans("~s~").is_empty());
    assert!(spans("~~~x~~~").is_empty());
    assert!(spans("===x===").is_empty());
    assert!(spans("a == b == c").is_empty());
    assert!(spans("**a").is_empty());
    assert!(spans("2 * 3 * 4").is_empty());
}

#[test]
fn emphasis_edge_cases() {
    // ***a*** → emphasis wrapping strong
    let mut sp = spans("***a***");
    assert_eq!(sp[0], span(InlineKind::Emphasis, "***a***", "**a**"));
    assert_eq!(sp[1], span(InlineKind::Strong, "**a**", "a"));
    // **a*b*c** → strong containing emphasis
    sp = spans("**a*b*c**");
    assert_eq!(sp[0], span(InlineKind::Strong, "**a*b*c**", "a*b*c"));
    assert_eq!(sp[1], span(InlineKind::Emphasis, "*b*", "b"));
    assert!(spans("snake_case_word").is_empty());
    assert!(spans("*not emphasis *").is_empty());
    assert!(spans("* not emphasis*").is_empty());
    assert_eq!(spans("a*b*c")[0].content, "b");
    assert!(spans("a_b_c").is_empty());
    sp = spans("**bold with _italic inside_**");
    assert_eq!(sp[0].kind, InlineKind::Strong);
    assert_eq!(sp[1], span(InlineKind::Emphasis, "_italic inside_", "italic inside"));
    sp = spans("*a **b** c*");
    assert_eq!(sp[0].kind, InlineKind::Emphasis);
    assert_eq!(sp[1].kind, InlineKind::Strong);
    assert_eq!(kinds_of("*a `*` b*"), [InlineKind::Emphasis, InlineKind::Code]);
    assert_eq!(kinds_of("**a ~~b~~ ==c==**"), [InlineKind::Strong, InlineKind::Strike, InlineKind::Highlight]);
    // rule of 3
    assert_eq!(spans("*a**b*")[0].text, "*a**b*");
    // mismatched counts leave literal leftovers
    assert_eq!(spans("**a*")[0].text, "*a*");
    assert_eq!(spans("*a**")[0].text, "*a*");
    let t = "**Bold**, *italic*, ***bold italic***, ~~strikethrough~~, ==highlight==, ==🟢green highlight== and __underscored bold__.";
    assert_eq!(
        kinds_of(t),
        [
            InlineKind::Strong,
            InlineKind::Emphasis,
            InlineKind::Emphasis,
            InlineKind::Strong,
            InlineKind::Strike,
            InlineKind::Highlight,
            InlineKind::Highlight,
            InlineKind::Strong,
        ]
    );
}

#[test]
fn inline_precedence() {
    // comments hide everything inside
    assert_eq!(kinds_of("%%**a** [[b]]%%"), [InlineKind::Comment]);
    // math before wikilinks
    assert_eq!(kinds_of("$[[a]]$"), [InlineKind::Math]);
    // wikilinks before tags and emphasis
    assert_eq!(kinds_of("[[#h|*x*]]").len(), 1);
    // autolink before html
    assert!(is_autolink(&kinds_of("<http://a.b>")[0]));
    // nothing on lines without trigger characters
    assert!(spans("just plain words here").is_empty());
}
