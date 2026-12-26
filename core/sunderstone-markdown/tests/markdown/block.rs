//! Port of `BlockTests.swift`: lines and blocks.

use sunderstone_markdown::*;

use crate::support::*;

#[test]
fn empty_and_trailing_newline() {
    let mut d = doc("");
    assert_eq!(d.lines.len(), 1);
    assert_eq!(d.lines[0].kind, LineKind::Blank);
    assert_eq!(d.lines[0].range, 0..0);
    d = doc("a\n");
    assert_eq!(d.lines.len(), 2);
    assert_eq!(d.lines[1].range, 2..2);
    assert_eq!(d.lines[1].kind, LineKind::Blank);
    d = doc("a\n\n  \nb");
    assert_eq!(d.lines.len(), 4);
    assert_eq!(d.lines[2].kind, LineKind::Blank);
    assert_eq!(d.lines[3].kind, LineKind::Paragraph);
    assert_eq!(d.lines[3].content, 6..7);
}

#[test]
fn crlf_lines() {
    let t = "# Title\r\n- item\r\n";
    let d = doc(t);
    assert_eq!(heading(&d.lines[0].kind).map(|h| h.0), Some(1));
    assert_eq!(slice(t, &d.lines[0].content), "Title");
    // The line range keeps the `\r`; content and markers stop before it.
    assert_eq!(d.lines[0].range, 0..8);
    assert_eq!(slice(t, &d.lines[1].content), "item");
}

#[test]
fn frontmatter() {
    let t = "---\ntags:\n  - sunderstone\ntitle: Hello: world\nempty:\n# comment\n---\n# Body";
    let mut d = doc(t);
    assert_eq!(d.lines[0].kind, LineKind::FrontmatterFence);
    assert_eq!(d.lines[6].kind, LineKind::FrontmatterFence);
    let f1 = frontmatter_of(&d.lines[1].kind).unwrap();
    assert_eq!(f1.0.map(|r| slice(t, &r)).as_deref(), Some("tags"));
    assert!(f1.1.is_none() && f1.2.is_none());
    let f2 = frontmatter_of(&d.lines[2].kind).unwrap();
    assert!(f2.0.is_none());
    assert_eq!(f2.2.map(|r| slice(t, &r)).as_deref(), Some("sunderstone"));
    let f3 = frontmatter_of(&d.lines[3].kind).unwrap();
    assert_eq!(f3.0.map(|r| slice(t, &r)).as_deref(), Some("title"));
    assert_eq!(f3.1.map(|r| slice(t, &r)).as_deref(), Some("Hello: world"));
    let f4 = frontmatter_of(&d.lines[4].kind).unwrap();
    assert_eq!(f4.0.map(|r| slice(t, &r)).as_deref(), Some("empty"));
    assert!(f4.1.is_none());
    assert_eq!(d.lines[5].kind, LineKind::Frontmatter { key: None, value: None, item: None });
    assert_eq!(d.blocks[0].kind, BlockKind::Frontmatter);
    assert_eq!(d.blocks[0].lines, 0..7);
    for l in &d.lines[..7] {
        assert_eq!(l.block, Some(0));
        assert!(l.inlines.is_empty());
    }
    assert!(heading(&d.lines[7].kind).is_some());

    // `...` closes, trailing spaces allowed
    d = doc("---  \na: 1\n...\nx");
    assert_eq!(d.lines[2].kind, LineKind::FrontmatterFence);
    // no closing fence → not frontmatter
    d = doc("---\na: 1\nb");
    assert_eq!(d.lines[0].kind, LineKind::Hr);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert!(d.blocks.is_empty());
    // only at the very first line
    d = doc("x\n---\na: 1\n---");
    assert_eq!(d.lines[1].kind, LineKind::Hr);
}

#[derive(Debug, PartialEq)]
struct H {
    level: usize,
    marker: String,
    closing: Option<String>,
    content: String,
}

fn h(level: usize, marker: &str, closing: Option<&str>, content: &str) -> H {
    H { level, marker: marker.into(), closing: closing.map(Into::into), content: content.into() }
}

#[test]
fn headings() {
    let t = "# One\n###### Six\n####### seven\n#tag\n#\n## Title ##\n### Title ###   \n# C#\n## ##\n   # spaced";
    let d = doc(t);
    let get = |i: usize| -> Option<H> {
        let x = heading(&d.lines[i].kind)?;
        Some(H {
            level: x.0,
            marker: slice(t, &x.1),
            closing: x.2.map(|c| slice(t, &c)),
            content: slice(t, &d.lines[i].content),
        })
    };
    assert_eq!(get(0), Some(h(1, "# ", None, "One")));
    assert_eq!(get(1), Some(h(6, "###### ", None, "Six")));
    assert_eq!(get(2), None);
    assert_eq!(get(3), None);
    assert_eq!(get(4), Some(h(1, "#", None, "")));
    assert_eq!(get(5), Some(h(2, "## ", Some(" ##"), "Title")));
    assert_eq!(get(6), Some(h(3, "### ", Some(" ###"), "Title")));
    assert_eq!(get(7), Some(h(1, "# ", None, "C#")));
    assert_eq!(get(8), Some(h(2, "## ", Some("##"), "")));
    assert_eq!(get(9), Some(h(1, "# ", None, "spaced")));
    // inline content in headings
    let t2 = "## Q4 **bold** #project/active";
    let d2 = doc(t2);
    let kinds: Vec<_> = d2.lines[0].inlines.iter().map(|x| x.kind.clone()).collect();
    assert_eq!(kinds, [InlineKind::Strong, InlineKind::Tag]);
}

#[test]
fn thematic_breaks() {
    for hr in ["---", "***", "___", "* * *", "- - -", "   ----", "_____ ", "*\t*\t*"] {
        assert_eq!(doc(hr).lines[0].kind, LineKind::Hr, "{hr:?}");
    }
    for not in ["--", "    ---", "-*-", "--- a", "**"] {
        assert_ne!(doc(not).lines[0].kind, LineKind::Hr, "{not:?}");
    }
    // no setext headings
    let mut d = doc("Setext heading\n--------------");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].kind, LineKind::Hr);
    d = doc("Text\n===");
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    let hr = doc("---");
    assert_eq!(hr.lines[0].content, 3..3);
}

#[test]
fn list_items() {
    let t = "- one\n* two\n+ three\n12. twelve\n3) three\n-\n- \n-no\n1.5 apples\n2026-11-11";
    let d = doc(t);
    let m = |i: usize| d.lines[i].list.clone();
    assert_eq!(m(0).map(|x| slice(t, &x.marker)).as_deref(), Some("-"));
    assert_eq!(slice(t, &d.lines[0].content), "one");
    assert_eq!(m(1).map(|x| slice(t, &x.marker)).as_deref(), Some("*"));
    assert_eq!(m(2).map(|x| slice(t, &x.marker)).as_deref(), Some("+"));
    assert_eq!(m(3).and_then(|x| x.ordered), Some(12));
    assert_eq!(m(3).map(|x| slice(t, &x.marker)).as_deref(), Some("12."));
    assert_eq!(m(4).and_then(|x| x.ordered), Some(3));
    assert_eq!(m(4).map(|x| slice(t, &x.marker)).as_deref(), Some("3)"));
    assert!(m(5).is_some() && d.lines[5].content.is_empty());
    assert!(m(6).is_some() && d.lines[6].content.is_empty());
    for l in &d.lines[7..10] {
        assert_eq!(l.kind, LineKind::Paragraph);
    }
    assert!(doc("1234567890. x").lines[0].list.is_none());
    assert_eq!(doc("123456789. x").lines[0].list.as_ref().and_then(|x| x.ordered), Some(123_456_789));
}

#[test]
fn task_boxes() {
    let t = "- [ ] todo\n- [x] done\n- [/] doing\n- [-] cancelled\n- [x]no\n- [ ]\n- [✓] unicode";
    let d = doc(t);
    let task = |i: usize| d.lines[i].list.as_ref().and_then(|x| x.task.clone());
    let tb = task(0).unwrap();
    assert_eq!(tb.state, ' ');
    assert!(!tb.is_checked());
    assert_eq!(slice(t, &tb.range), "[ ]");
    assert_eq!(slice(t, &d.lines[0].content), "todo");
    assert_eq!(d.lines[0].list.as_ref().map(|x| slice(t, &x.prefix)).as_deref(), Some("- [ ] "));
    assert!(task(1).unwrap().is_checked());
    assert_eq!(task(2).map(|x| x.state), Some('/'));
    assert_eq!(task(3).map(|x| x.state), Some('-'));
    assert_eq!(task(4), None);
    assert_eq!(slice(t, &d.lines[4].content), "[x]no");
    assert_eq!(task(5).map(|x| x.state), Some(' '));
    assert!(d.lines[5].content.is_empty());
    assert_eq!(task(6).map(|x| x.state), Some('✓'));
    assert_eq!(slice(t, &d.lines[6].content), "unicode");
}

#[test]
fn list_levels() {
    let t = "1. First\n2. Second\n   - Nested bullet\n     - Deeper\n3. Third\n- [ ] a\n\t- [ ] tab\n\t\t- deeper tab\n  - two\n- top";
    let d = doc(t);
    let lv: Vec<usize> = d.lines.iter().map(|l| l.list.as_ref().unwrap().level).collect();
    assert_eq!(lv, [0, 0, 1, 2, 0, 0, 1, 2, 1, 0]);
    let m = d.lines[2].list.as_ref().unwrap();
    assert_eq!(slice(t, &m.indent), "   ");
    assert_eq!(slice(t, &m.prefix), "   - ");
    assert_eq!(d.lines[2].indent_level, 0);
}

#[test]
fn continuation_lines() {
    let t = "- item\n  continued *text*\n\n  after blank\n    - nested\n      deep text\n  back to one\nplain\n  not continuation";
    let mut d = doc(t);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].indent_level, 1);
    assert_eq!(slice(t, &d.lines[1].content), "continued *text*");
    assert_eq!(d.lines[1].inlines[0].kind, InlineKind::Emphasis);
    assert_eq!(d.lines[3].indent_level, 1, "context survives blank lines");
    assert_eq!(d.lines[4].list.as_ref().map(|x| x.level), Some(1));
    assert_eq!(d.lines[5].indent_level, 2);
    assert_eq!(d.lines[6].indent_level, 1);
    assert_eq!(d.lines[7].indent_level, 0);
    assert_eq!(d.lines[8].indent_level, 0, "list context ended by `plain`");
    assert_eq!(slice(t, &d.lines[8].content), "  not continuation");
    // a single space doesn't make a continuation
    d = doc("- a\n b");
    assert_eq!(d.lines[1].indent_level, 0);
}

#[test]
fn code_fences() {
    let t = "```Rust ignore\nlet x = **1**;\n```\n~~~\n# not heading\n~~~~\nafter";
    let mut d = doc(t);
    assert_eq!(d.lines[0].kind, fence(true, "rust"));
    assert_eq!(d.lines[1].kind, LineKind::Code);
    assert!(d.lines[1].inlines.is_empty());
    assert_eq!(d.lines[1].content, d.lines[1].range.end..d.lines[1].range.end);
    assert_eq!(d.lines[2].kind, fence(false, ""));
    assert_eq!(d.blocks[0].kind, BlockKind::Code { lang: "rust".into(), closed: true });
    assert_eq!(d.blocks[0].lines, 0..3);
    assert_eq!(d.lines[4].kind, LineKind::Code);
    assert_eq!(d.lines[5].kind, fence(false, ""));
    assert_eq!(d.blocks[1].kind, BlockKind::Code { lang: "".into(), closed: true });
    assert_eq!(d.lines[6].kind, LineKind::Paragraph);
    assert_eq!(d.lines[6].block, None);

    // closing fence must be same char and at least as long
    d = doc("````\n```\n~~~~\n````");
    assert_eq!(d.lines[1].kind, LineKind::Code);
    assert_eq!(d.lines[2].kind, LineKind::Code);
    assert!(is_closing_fence(&d.lines[3].kind));
    // unclosed runs to EOF
    d = doc("text\n```py\nprint(1)\n\n- x");
    assert_eq!(d.blocks[0].kind, BlockKind::Code { lang: "py".into(), closed: false });
    assert_eq!(d.blocks[0].lines, 1..5);
    assert_eq!(d.lines[4].kind, LineKind::Code);
    // nested in a list (indented)
    d = doc("- item\n    ```js\n    x\n    ```\n  more");
    assert!(is_opening_fence(&d.lines[1].kind));
    assert_eq!(d.lines[4].indent_level, 1);
    // backtick info string containing a backtick is not a fence
    assert_eq!(doc("```a`b```").lines[0].kind, LineKind::Paragraph);
    assert_eq!(doc("``not").lines[0].kind, LineKind::Paragraph);
}

#[test]
fn display_math() {
    let mut t = "$$ x^2 $$\n$$\n\\int_0^1\nf(x)\n$$\nafter";
    let mut d = doc(t);
    assert_eq!(tex(&d.lines[0].kind).map(|r| slice(t, &r)).as_deref(), Some("x^2"));
    assert_eq!(d.blocks[0].kind, BlockKind::Math { tex: "x^2".into() });
    assert_eq!(d.blocks[0].lines, 0..1);
    assert_eq!(d.lines[1].kind, LineKind::MathFence);
    assert_eq!(tex(&d.lines[2].kind).map(|r| slice(t, &r)).as_deref(), Some("\\int_0^1"));
    assert_eq!(d.lines[4].kind, LineKind::MathFence);
    assert_eq!(d.blocks[1].kind, BlockKind::Math { tex: "\\int_0^1\nf(x)".into() });
    assert_eq!(d.blocks[1].lines, 1..5);
    assert_eq!(d.lines[5].kind, LineKind::Paragraph);

    // closing line with TeX before the `$$`
    t = "$$\na +\nb $$";
    d = doc(t);
    assert_eq!(tex(&d.lines[2].kind).map(|r| slice(t, &r)).as_deref(), Some("b"));
    assert_eq!(d.blocks[0].kind, BlockKind::Math { tex: "a +\nb".into() });
    // unclosed → paragraph
    d = doc("$$\nx = 1\n\ntext");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert!(d.blocks.is_empty());
}

#[test]
fn block_comments() {
    let t = "%%\nA block comment.\n%%\n%% opening text\nmiddle\nend %%\nVisible %%inline%% text";
    let mut d = doc(t);
    assert_eq!(d.lines[0].kind, LineKind::CommentFence);
    assert_eq!(d.lines[1].kind, LineKind::Comment);
    assert_eq!(d.lines[2].kind, LineKind::CommentFence);
    assert_eq!(d.lines[3].kind, LineKind::Comment);
    assert_eq!(d.lines[5].kind, LineKind::Comment);
    assert_eq!(d.blocks.len(), 2);
    assert!(d.blocks.iter().all(|b| b.kind == BlockKind::Comment));
    assert_eq!(d.blocks[1].lines, 3..6);
    assert_eq!(d.lines[6].kind, LineKind::Paragraph);
    assert_eq!(d.lines[6].inlines[0].kind, InlineKind::Comment);
    // unclosed → plain paragraphs
    d = doc("%% never closed\nnext");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert!(d.lines[0].inlines.is_empty());
    // same-line closing → inline comment, not a block
    d = doc("%%inline%%\nx\n%%");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Comment);
}

#[test]
fn tables() {
    let mut t = "| Feature | Status | Priority |\n| :------ | :----: | -------: |\n| **Tables** | ✅ | 2 |\n| [[Formatting]] | 🚧 | 3 |\nafter";
    let mut d = doc(t);
    let r0 = table_row(&d.lines[0].kind).unwrap();
    assert!(r0.0);
    assert_eq!(r0.1.iter().map(|c| slice(t, c)).collect::<Vec<_>>(), ["Feature", "Status", "Priority"]);
    assert_eq!(r0.2.len(), 4);
    assert_eq!(slice(t, &d.lines[0].content), "Feature | Status | Priority");
    assert_eq!(d.lines[1].kind, LineKind::TableDelimiter);
    assert_eq!(d.blocks[0].kind, BlockKind::Table { aligns: vec![Align::Left, Align::Center, Align::Right] });
    assert_eq!(d.blocks[0].lines, 0..4);
    let r2 = table_row(&d.lines[2].kind).unwrap();
    assert!(!r2.0);
    assert_eq!(slice(t, &r2.1[1]), "✅");
    assert_eq!(d.lines[2].inlines[0].kind, InlineKind::Strong);
    assert!(is_wiki_link(&d.lines[3].inlines[0].kind));
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);
    assert_eq!(d.lines[4].block, None);

    // no outer pipes, default alignment
    t = "Name | Value\n--- | ---\nalpha | 1\n\nbeta | 2";
    d = doc(t);
    let r = table_row(&d.lines[0].kind).unwrap();
    assert_eq!(r.1.iter().map(|c| slice(t, c)).collect::<Vec<_>>(), ["Name", "Value"]);
    assert_eq!(r.2.len(), 1);
    assert_eq!(d.blocks[0].kind, BlockKind::Table { aligns: vec![Align::Default, Align::Default] });
    assert_eq!(d.blocks[0].lines, 0..3);
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);
}

#[test]
fn table_escaped_pipes_and_empty_cells() {
    let t = "| a \\| b | [[Note\\|alias]] |\n|---|---|\n| | x |\n||y|";
    let d = doc(t);
    let r0 = table_row(&d.lines[0].kind).unwrap();
    assert_eq!(r0.1.len(), 2);
    assert_eq!(slice(t, &r0.1[0]), "a \\| b");
    assert_eq!(r0.2.len(), 3);
    let inl = &d.lines[0].inlines;
    assert_eq!(inl[0].kind, InlineKind::Escape);
    assert_eq!(slice(t, &inl[0].content), "|");
    let wl = inl.iter().find(|x| is_wiki_link(&x.kind)).unwrap();
    assert_eq!(wl.kind, wiki("Note", None, false));
    assert_eq!(slice(t, &wl.content), "alias");
    // `| |` → empty cell one unit after the pipe; `||` → right after the pipe
    let r2 = table_row(&d.lines[2].kind).unwrap();
    assert_eq!(r2.1[0], r2.2[0].end + 1..r2.2[0].end + 1);
    let r3 = table_row(&d.lines[3].kind).unwrap();
    assert_eq!(r3.1[0], r3.2[0].end..r3.2[0].end);
    assert_eq!(slice(t, &r3.1[1]), "y");
}

#[test]
fn table_requirements() {
    // column count mismatch → not a table
    let d = doc("| a | b |\n|---|\n| c | d |");
    assert!(d.blocks.is_empty());
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    // delimiter row needs dashes and a pipe
    assert!(doc("a | b\n:: | ::").blocks.is_empty());
    assert!(doc("| a |\n---").blocks.is_empty());
    assert_eq!(doc("| a |\n|---|").blocks.len(), 1);
    // header without a pipe is not a table
    assert!(doc("a\n|---|").blocks.is_empty());
}

#[test]
fn quotes() {
    let t = "> A quote with *emphasis*.\n> It spans two lines.\n>> nested\n> > also nested\n>\n> - item\n>   cont\n> # Heading\n> ```js\n> # code\n> ```\nafter";
    let mut d = doc(t);
    assert_eq!(d.blocks[0].kind, BlockKind::Quote);
    assert_eq!(d.blocks[0].lines, 0..11);
    for l in &d.lines[..11] {
        assert_eq!(l.block, Some(0));
        assert!(l.quote.is_some());
    }
    let q = d.lines[0].quote.as_ref().unwrap();
    assert_eq!(q.depth, 1);
    assert_eq!(slice(t, &q.range), "> ");
    assert_eq!(slice(t, &d.lines[0].content), "A quote with *emphasis*.");
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Emphasis);
    assert_eq!(d.lines[2].quote.as_ref().map(|q| q.depth), Some(2));
    assert_eq!(d.lines[2].quote.as_ref().map(|q| slice(t, &q.range)).as_deref(), Some(">> "));
    assert_eq!(d.lines[3].quote.as_ref().map(|q| q.depth), Some(2));
    assert_eq!(d.lines[4].kind, LineKind::Blank);
    assert_eq!(d.lines[5].kind, LineKind::ListItem);
    assert_eq!(d.lines[5].list.as_ref().map(|x| slice(t, &x.prefix)).as_deref(), Some("- "));
    assert_eq!(d.lines[6].indent_level, 1);
    assert_eq!(heading(&d.lines[7].kind).map(|h| h.0), Some(1));
    assert_eq!(d.lines[8].kind, fence(true, "js"));
    assert_eq!(d.lines[9].kind, LineKind::Code);
    assert!(is_closing_fence(&d.lines[10].kind));
    assert!(d.lines[11].quote.is_none());
    assert_eq!(d.blocks.len(), 1, "code inside a quote has no block of its own");
    // a blank line ends the run (no lazy continuation)
    d = doc("> a\n\n> b\nlazy");
    assert_eq!(d.blocks.len(), 2);
    assert!(d.lines[3].quote.is_none());
    // tables / math are not recognised in quotes
    d = doc("> | a |\n> |---|\n> $$\n> x\n> $$");
    assert!(d.lines.iter().all(|l| l.kind == LineKind::Paragraph));
}

#[test]
fn callouts() {
    let t = "> [!TIP] Live preview\n> Callouts support **Markdown**.\n> > [!note]\n> > A nested note.\n> back\n\n> [!warning]- Folded by default\n> hidden\n\n> [!info]+\n\n> [!bad type] x";
    let d = doc(t);
    let c0 = callout(&d.lines[0].kind).unwrap();
    assert_eq!(c0.0, "tip");
    assert_eq!(c0.1, None);
    assert_eq!(slice(t, &c0.2), "[!TIP] ");
    assert_eq!(slice(t, &c0.3), "Live preview");
    assert_eq!(d.blocks[0].kind, BlockKind::Callout { callout: "tip".into(), fold: None });
    assert_eq!(d.blocks[0].lines, 0..5);
    assert_eq!(d.lines[1].inlines[0].kind, InlineKind::Strong);
    // nested callout header + its own block; lines still point at the outer block
    let c2 = callout(&d.lines[2].kind).unwrap();
    assert_eq!(c2.0, "note");
    assert!(c2.3.is_empty());
    assert_eq!(d.lines[2].block, Some(0));
    assert_eq!(d.blocks[1].kind, BlockKind::Callout { callout: "note".into(), fold: None });
    assert_eq!(d.blocks[1].lines, 2..4);
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);

    let c6 = callout(&d.lines[6].kind).unwrap();
    assert!(c6.0 == "warning" && c6.1 == Some('-'));
    assert_eq!(slice(t, &c6.2), "[!warning]- ");
    assert_eq!(slice(t, &c6.3), "Folded by default");
    assert_eq!(d.blocks[2].kind, BlockKind::Callout { callout: "warning".into(), fold: Some('-') });

    let c9 = callout(&d.lines[9].kind).unwrap();
    assert_eq!(c9.1, Some('+'));
    assert_eq!(c9.3, d.lines[9].range.end..d.lines[9].range.end);
    assert_eq!(d.lines[11].kind, LineKind::Paragraph);
    assert_eq!(d.blocks[4].kind, BlockKind::Quote);
}

#[test]
fn embeds() {
    let t = "![[sunderstone-logo.png|160]]\n  ![[img.png|300x200]]  \n![[Tables#Tables]]\n![alt|300](my%20pic.png)\n![alt](https://x.com/a%20b.png \"t\")\n![[a]] and text\n![x](y) ![z](w)";
    let mut d = doc(t);
    let embed = |target: &str, width: Option<u32>, height: Option<u32>, wiki: bool| LineKind::Embed {
        target: target.into(),
        width,
        height,
        wiki,
    };
    assert_eq!(d.lines[0].kind, embed("sunderstone-logo.png", Some(160), None, true));
    assert!(
        matches!(d.lines[0].inlines[0].kind, InlineKind::WikiLink { embed: true, .. }),
        "not an embed wikilink"
    );
    assert_eq!(d.lines[1].kind, embed("img.png", Some(300), Some(200), true));
    assert_eq!(slice(t, &d.lines[1].content), "![[img.png|300x200]]");
    assert_eq!(d.lines[2].kind, embed("Tables", None, None, true));
    assert_eq!(d.lines[3].kind, embed("my pic.png", Some(300), None, false));
    assert!(is_image(&d.lines[3].inlines[0].kind));
    assert_eq!(d.lines[4].kind, embed("https://x.com/a%20b.png", None, None, false));
    assert_eq!(d.lines[5].kind, LineKind::Paragraph);
    assert_eq!(d.lines[6].kind, LineKind::Paragraph);
    // embeds inside callouts
    d = doc("> [!info] Embedding\n> ![[Tables#Tables]]");
    assert!(is_embed(&d.lines[1].kind));
    assert_eq!(d.lines[1].block, Some(0));
}

#[test]
fn galleries() {
    let t = "![](a.png, b.png)\n![trip](one.jpg,two.jpg , <with, comma.png>, my%20pic.png)\n![](a.png)\n![](a.png, )\n![x](y) ![z](w)";
    let d = doc(t);
    let gallery = |t: &[&str]| LineKind::Gallery { targets: t.iter().map(|s| s.to_string()).collect() };
    assert_eq!(d.lines[0].kind, gallery(&["a.png", "b.png"]));
    assert_eq!(d.lines[1].kind, gallery(&["one.jpg", "two.jpg", "with, comma.png", "my pic.png"]));
    assert!(is_embed(&d.lines[2].kind), "one path is an image");
    assert!(!matches!(d.lines[3].kind, LineKind::Gallery { .. }), "an empty path isn't a gallery");
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);
}

#[test]
fn footnote_definitions() {
    let t = "[^1]: Footnotes are *styled*.\n[^long-name]:x\n[^]: no\n[^a b]: no";
    let d = doc(t);
    assert_eq!(footnote_label(&d.lines[0].kind).map(|r| slice(t, &r)).as_deref(), Some("[^1]: "));
    assert_eq!(slice(t, &d.lines[0].content), "Footnotes are *styled*.");
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Emphasis);
    assert_eq!(footnote_label(&d.lines[1].kind).map(|r| slice(t, &r)).as_deref(), Some("[^long-name]:"));
    assert_eq!(d.lines[2].kind, LineKind::Paragraph);
    assert_eq!(d.lines[3].kind, LineKind::Paragraph);
}

/// The old Rust `utf8_offsets`, with the same text.
#[test]
fn non_ascii_offsets() {
    let t = "# Привет **мир** 🎉 #тег\n| Имя | Эмодзи |\n|---|---|\n| Ёж | 🦔 |\n- [ ] задача ==важно==";
    let d = doc(t);
    assert_eq!(slice(t, &d.lines[0].content), "Привет **мир** 🎉 #тег");
    let inl = &d.lines[0].inlines;
    assert_eq!(inl[0].kind, InlineKind::Strong);
    assert_eq!(slice(t, &inl[0].content), "мир");
    assert_eq!(inl[1].kind, InlineKind::Tag);
    assert_eq!(slice(t, &inl[1].range), "#тег");
    let r3 = table_row(&d.lines[3].kind).unwrap();
    assert_eq!(slice(t, &r3.1[0]), "Ёж");
    assert_eq!(slice(t, &r3.1[1]), "🦔");
    assert_eq!(slice(t, &d.lines[4].content), "задача ==важно==");
    assert_eq!(d.lines[4].inlines[0].kind, InlineKind::Highlight);
    assert_eq!(slice(t, &d.lines[4].inlines[0].content), "важно");
}
