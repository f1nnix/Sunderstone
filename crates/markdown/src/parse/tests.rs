use std::ops::Range;

use super::parse;
use crate::model::*;

// ----- helpers ---------------------------------------------------------------

/// Structural invariants every parse result must satisfy.
pub(crate) fn check_invariants(text: &str, d: &Document) {
    assert!(!d.lines.is_empty(), "no lines");
    let mut pos = 0;
    for (i, l) in d.lines.iter().enumerate() {
        let ctx = || format!("line {i} {:?} of {:?}", &text[l.range.clone()], text);
        assert_eq!(l.range.start, pos, "{}", ctx());
        assert!(l.range.end <= text.len() && l.range.start <= l.range.end, "{}", ctx());
        assert!(!text[l.range.clone()].contains('\n'), "{}", ctx());
        pos = l.range.end + 1;
        let within = |r: &Range<usize>, what: &str| {
            assert!(
                r.start <= r.end && r.start >= l.range.start && r.end <= l.range.end,
                "{what} {r:?} outside line {:?}: {}",
                l.range,
                ctx()
            );
            assert!(text.is_char_boundary(r.start) && text.is_char_boundary(r.end), "{what} {r:?} not on char boundary: {}", ctx());
        };
        within(&l.content, "content");
        if let Some(q) = &l.quote {
            within(&q.range, "quote");
            assert!(q.depth >= 1);
            assert_eq!(q.range.start, l.range.start);
            assert!(l.content.start >= q.range.end, "content before quote prefix: {}", ctx());
        }
        assert_eq!(matches!(l.kind, LineKind::ListItem), l.list.is_some(), "{}", ctx());
        if let Some(m) = &l.list {
            within(&m.indent, "indent");
            within(&m.marker, "marker");
            within(&m.prefix, "prefix");
            assert_eq!(m.prefix.end, l.content.start, "{}", ctx());
            assert!(m.indent.end <= m.marker.start && m.marker.end <= m.prefix.end);
            if let Some(t) = &m.task {
                within(&t.range, "task");
                assert!(t.range.start >= m.marker.end && t.range.end <= m.prefix.end);
            }
        }
        match &l.kind {
            LineKind::Heading { level, marker, closing } => {
                assert!((1..=6).contains(level));
                within(marker, "heading marker");
                assert_eq!(marker.end, l.content.start);
                if let Some(c) = closing {
                    within(c, "closing");
                    assert!(c.start >= l.content.end);
                }
            }
            LineKind::CalloutHeader { marker, title, .. } => {
                within(marker, "callout marker");
                within(title, "callout title");
                assert!(marker.end <= title.start);
                assert_eq!(*title, l.content);
            }
            LineKind::Math { tex } => within(tex, "tex"),
            LineKind::Frontmatter { key, value, item } => {
                for r in [key, value, item].into_iter().flatten() {
                    within(r, "frontmatter");
                }
            }
            LineKind::TableRow { cells, pipes, .. } => {
                assert!(!cells.is_empty());
                for c in cells {
                    within(c, "cell");
                }
                for p in pipes {
                    within(p, "pipe");
                    assert_eq!(&text[p.clone()], "|");
                }
                assert!(cells.windows(2).all(|w| w[0].end <= w[1].start));
            }
            LineKind::FootnoteDef { label } => {
                within(label, "label");
                assert_eq!(label.end, l.content.start);
            }
            _ => {}
        }
        let mut last = 0;
        for x in &l.inlines {
            within(&x.range, "inline");
            assert!(x.range.start >= last, "inlines unsorted: {}", ctx());
            last = x.range.start;
            assert!(x.content.start >= x.range.start && x.content.end <= x.range.end, "content outside inline {x:?}: {}", ctx());
            assert!(text.is_char_boundary(x.content.start) && text.is_char_boundary(x.content.end));
            let mut mlast = x.range.start;
            for m in &x.marks {
                assert!(m.start >= mlast && m.end <= x.range.end && m.start <= m.end, "mark {m:?} of {x:?}: {}", ctx());
                assert!(text.is_char_boundary(m.start) && text.is_char_boundary(m.end));
                mlast = m.end;
            }
        }
        for (a, x) in l.inlines.iter().enumerate() {
            for y in &l.inlines[a + 1..] {
                let disjoint = x.range.end <= y.range.start || y.range.end <= x.range.start;
                let nested = (x.range.start <= y.range.start && y.range.end <= x.range.end)
                    || (y.range.start <= x.range.start && x.range.end <= y.range.end);
                assert!(disjoint || nested, "overlapping inlines {x:?} {y:?}: {}", ctx());
            }
        }
        if let Some(b) = l.block {
            assert!(b < d.blocks.len() && d.blocks[b].lines.contains(&i), "{}", ctx());
        }
    }
    assert_eq!(pos, text.len() + 1);
    for (k, b) in d.blocks.iter().enumerate() {
        assert!(b.lines.start < b.lines.end && b.lines.end <= d.lines.len());
        assert_eq!(b.range.start, d.lines[b.lines.start].range.start);
        assert_eq!(b.range.end, d.lines[b.lines.end - 1].range.end);
        for j in b.lines.clone() {
            let owner = d.lines[j].block.expect("block member without block index");
            let o = &d.blocks[owner].lines;
            assert!(owner == k || (o.start <= b.lines.start && b.lines.end <= o.end), "block {k} line {j}");
        }
    }
}

fn doc(text: &str) -> Document {
    let d = parse(text);
    check_invariants(text, &d);
    d
}

fn s<'a>(text: &'a str, r: &Range<usize>) -> &'a str {
    &text[r.clone()]
}

/// Inline kinds with their full text and content text for a one-line paragraph.
fn spans(text: &str) -> Vec<(InlineKind, String, String)> {
    let d = doc(text);
    d.lines[0]
        .inlines
        .iter()
        .map(|x| (x.kind.clone(), s(text, &x.range).to_string(), s(text, &x.content).to_string()))
        .collect()
}

fn marks(text: &str, idx: usize) -> Vec<String> {
    let d = doc(text);
    d.lines[0].inlines[idx].marks.iter().map(|m| s(text, m).to_string()).collect()
}

fn kinds_of(text: &str) -> Vec<InlineKind> {
    spans(text).into_iter().map(|x| x.0).collect()
}

// ----- lines and blocks --------------------------------------------------------

#[test]
fn empty_and_trailing_newline() {
    let d = doc("");
    assert_eq!(d.lines.len(), 1);
    assert_eq!(d.lines[0].kind, LineKind::Blank);
    assert_eq!(d.lines[0].range, 0..0);
    let d = doc("a\n");
    assert_eq!(d.lines.len(), 2);
    assert_eq!(d.lines[1].range, 2..2);
    assert_eq!(d.lines[1].kind, LineKind::Blank);
    let d = doc("a\n\n  \nb");
    assert_eq!(d.lines.len(), 4);
    assert_eq!(d.lines[2].kind, LineKind::Blank);
    assert_eq!(d.lines[3].kind, LineKind::Paragraph);
    assert_eq!(d.lines[3].content, 6..7);
}

#[test]
fn crlf_lines() {
    let t = "# Title\r\n- item\r\n";
    let d = doc(t);
    assert!(matches!(d.lines[0].kind, LineKind::Heading { level: 1, .. }));
    assert_eq!(s(t, &d.lines[0].content), "Title");
    assert_eq!(d.lines[0].range, 0..8);
    assert_eq!(s(t, &d.lines[1].content), "item");
}

#[test]
fn frontmatter() {
    let t = "---\ntags:\n  - safire\ntitle: Hello: world\nempty:\n# comment\n---\n# Body";
    let d = doc(t);
    assert_eq!(d.lines[0].kind, LineKind::FrontmatterFence);
    assert_eq!(d.lines[6].kind, LineKind::FrontmatterFence);
    let LineKind::Frontmatter { key, value, item } = &d.lines[1].kind else { panic!() };
    assert_eq!(s(t, key.as_ref().unwrap()), "tags");
    assert!(value.is_none() && item.is_none());
    let LineKind::Frontmatter { key, item, .. } = &d.lines[2].kind else { panic!() };
    assert!(key.is_none());
    assert_eq!(s(t, item.as_ref().unwrap()), "safire");
    let LineKind::Frontmatter { key, value, .. } = &d.lines[3].kind else { panic!() };
    assert_eq!(s(t, key.as_ref().unwrap()), "title");
    assert_eq!(s(t, value.as_ref().unwrap()), "Hello: world");
    let LineKind::Frontmatter { key, value, .. } = &d.lines[4].kind else { panic!() };
    assert_eq!(s(t, key.as_ref().unwrap()), "empty");
    assert!(value.is_none());
    assert_eq!(d.lines[5].kind, LineKind::Frontmatter { key: None, value: None, item: None });
    assert_eq!(d.blocks[0].kind, BlockKind::Frontmatter);
    assert_eq!(d.blocks[0].lines, 0..7);
    for l in &d.lines[..7] {
        assert_eq!(l.block, Some(0));
        assert!(l.inlines.is_empty());
    }
    assert!(matches!(d.lines[7].kind, LineKind::Heading { .. }));

    // `...` closes, trailing spaces allowed
    let d = doc("---  \na: 1\n...\nx");
    assert_eq!(d.lines[2].kind, LineKind::FrontmatterFence);
    // no closing fence → not frontmatter
    let d = doc("---\na: 1\nb");
    assert_eq!(d.lines[0].kind, LineKind::Hr);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert!(d.blocks.is_empty());
    // only at the very first line
    let d = doc("x\n---\na: 1\n---");
    assert_eq!(d.lines[1].kind, LineKind::Hr);
}

#[test]
fn headings() {
    let t = "# One\n###### Six\n####### seven\n#tag\n#\n## Title ##\n### Title ###   \n# C#\n## ##\n   # spaced";
    let d = doc(t);
    let h = |i: usize| match &d.lines[i].kind {
        LineKind::Heading { level, marker, closing } => {
            Some((*level, s(t, marker).to_string(), closing.as_ref().map(|c| s(t, c).to_string()), s(t, &d.lines[i].content).to_string()))
        }
        _ => None,
    };
    assert_eq!(h(0), Some((1, "# ".into(), None, "One".into())));
    assert_eq!(h(1), Some((6, "###### ".into(), None, "Six".into())));
    assert_eq!(h(2), None);
    assert_eq!(h(3), None);
    assert_eq!(h(4), Some((1, "#".into(), None, "".into())));
    assert_eq!(h(5), Some((2, "## ".into(), Some(" ##".into()), "Title".into())));
    assert_eq!(h(6), Some((3, "### ".into(), Some(" ###".into()), "Title".into())));
    assert_eq!(h(7), Some((1, "# ".into(), None, "C#".into())));
    assert_eq!(h(8), Some((2, "## ".into(), Some("##".into()), "".into())));
    assert_eq!(h(9), Some((1, "# ".into(), None, "spaced".into())));
    // inline content in headings
    let t = "## Q4 **bold** #project/active";
    let d = doc(t);
    let k: Vec<_> = d.lines[0].inlines.iter().map(|x| x.kind.clone()).collect();
    assert_eq!(k, vec![InlineKind::Strong, InlineKind::Tag]);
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
    let d = doc("Setext heading\n--------------");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].kind, LineKind::Hr);
    let d = doc("Text\n===");
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    let hr = doc("---");
    assert_eq!(hr.lines[0].content, 3..3);
}

#[test]
fn list_items() {
    let t = "- one\n* two\n+ three\n12. twelve\n3) three\n-\n- \n-no\n1.5 apples\n2026-11-11";
    let d = doc(t);
    let m = |i: usize| d.lines[i].list.as_ref();
    assert_eq!(s(t, &m(0).unwrap().marker), "-");
    assert_eq!(s(t, &d.lines[0].content), "one");
    assert_eq!(s(t, &m(1).unwrap().marker), "*");
    assert_eq!(s(t, &m(2).unwrap().marker), "+");
    assert_eq!(m(3).unwrap().ordered, Some(12));
    assert_eq!(s(t, &m(3).unwrap().marker), "12.");
    assert_eq!(m(4).unwrap().ordered, Some(3));
    assert_eq!(s(t, &m(4).unwrap().marker), "3)");
    assert!(m(5).is_some() && d.lines[5].content.is_empty());
    assert!(m(6).is_some() && d.lines[6].content.is_empty());
    for i in 7..10 {
        assert_eq!(d.lines[i].kind, LineKind::Paragraph, "{i}");
    }
    assert!(doc("1234567890. x").lines[0].list.is_none());
    assert_eq!(doc("123456789. x").lines[0].list.as_ref().unwrap().ordered, Some(123456789));
}

#[test]
fn task_boxes() {
    let t = "- [ ] todo\n- [x] done\n- [/] doing\n- [-] cancelled\n- [x]no\n- [ ]\n- [✓] unicode";
    let d = doc(t);
    let task = |i: usize| d.lines[i].list.as_ref().unwrap().task.clone();
    let tb = task(0).unwrap();
    assert_eq!(tb.state, ' ');
    assert!(!tb.is_checked());
    assert_eq!(s(t, &tb.range), "[ ]");
    assert_eq!(s(t, &d.lines[0].content), "todo");
    assert_eq!(s(t, &d.lines[0].list.as_ref().unwrap().prefix), "- [ ] ");
    assert!(task(1).unwrap().is_checked());
    assert_eq!(task(2).unwrap().state, '/');
    assert_eq!(task(3).unwrap().state, '-');
    assert!(task(4).is_none());
    assert_eq!(s(t, &d.lines[4].content), "[x]no");
    assert_eq!(task(5).unwrap().state, ' ');
    assert!(d.lines[5].content.is_empty());
    assert_eq!(task(6).unwrap().state, '✓');
    assert_eq!(s(t, &d.lines[6].content), "unicode");
}

#[test]
fn list_levels() {
    let t = "1. First\n2. Second\n   - Nested bullet\n     - Deeper\n3. Third\n- [ ] a\n\t- [ ] tab\n\t\t- deeper tab\n  - two\n- top";
    let d = doc(t);
    let lv: Vec<u8> = d.lines.iter().map(|l| l.list.as_ref().unwrap().level).collect();
    assert_eq!(lv, vec![0, 0, 1, 2, 0, 0, 1, 2, 1, 0]);
    let m = d.lines[2].list.as_ref().unwrap();
    assert_eq!(s(t, &m.indent), "   ");
    assert_eq!(s(t, &m.prefix), "   - ");
    assert_eq!(d.lines[2].indent_level, 0);
}

#[test]
fn continuation_lines() {
    let t = "- item\n  continued *text*\n\n  after blank\n    - nested\n      deep text\n  back to one\nplain\n  not continuation";
    let d = doc(t);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].indent_level, 1);
    assert_eq!(s(t, &d.lines[1].content), "continued *text*");
    assert_eq!(d.lines[1].inlines[0].kind, InlineKind::Emphasis);
    assert_eq!(d.lines[3].indent_level, 1, "context survives blank lines");
    assert_eq!(d.lines[4].list.as_ref().unwrap().level, 1);
    assert_eq!(d.lines[5].indent_level, 2);
    assert_eq!(d.lines[6].indent_level, 1);
    assert_eq!(d.lines[7].indent_level, 0);
    assert_eq!(d.lines[8].indent_level, 0, "list context ended by `plain`");
    assert_eq!(s(t, &d.lines[8].content), "  not continuation");
    // a single space doesn't make a continuation
    let d = doc("- a\n b");
    assert_eq!(d.lines[1].indent_level, 0);
}

#[test]
fn code_fences() {
    let t = "```Rust ignore\nlet x = **1**;\n```\n~~~\n# not heading\n~~~~\nafter";
    let d = doc(t);
    assert_eq!(d.lines[0].kind, LineKind::CodeFence { open: true, lang: "rust".into() });
    assert_eq!(d.lines[1].kind, LineKind::Code);
    assert!(d.lines[1].inlines.is_empty());
    assert_eq!(d.lines[1].content, d.lines[1].range.end..d.lines[1].range.end);
    assert_eq!(d.lines[2].kind, LineKind::CodeFence { open: false, lang: String::new() });
    assert_eq!(d.blocks[0].kind, BlockKind::Code { lang: "rust".into(), closed: true });
    assert_eq!(d.blocks[0].lines, 0..3);
    assert_eq!(d.lines[4].kind, LineKind::Code);
    assert_eq!(d.lines[5].kind, LineKind::CodeFence { open: false, lang: String::new() });
    assert_eq!(d.blocks[1].kind, BlockKind::Code { lang: String::new(), closed: true });
    assert_eq!(d.lines[6].kind, LineKind::Paragraph);
    assert_eq!(d.lines[6].block, None);

    // closing fence must be same char and at least as long
    let d = doc("````\n```\n~~~~\n````");
    assert_eq!(d.lines[1].kind, LineKind::Code);
    assert_eq!(d.lines[2].kind, LineKind::Code);
    assert!(matches!(d.lines[3].kind, LineKind::CodeFence { open: false, .. }));
    // unclosed runs to EOF
    let d = doc("text\n```py\nprint(1)\n\n- x");
    assert_eq!(d.blocks[0].kind, BlockKind::Code { lang: "py".into(), closed: false });
    assert_eq!(d.blocks[0].lines, 1..5);
    assert_eq!(d.lines[4].kind, LineKind::Code);
    // nested in a list (indented)
    let d = doc("- item\n    ```js\n    x\n    ```\n  more");
    assert!(matches!(d.lines[1].kind, LineKind::CodeFence { open: true, .. }));
    assert_eq!(d.lines[4].indent_level, 1);
    // backtick info string containing a backtick is not a fence
    assert_eq!(doc("```a`b```").lines[0].kind, LineKind::Paragraph);
    assert_eq!(doc("``not").lines[0].kind, LineKind::Paragraph);
}

#[test]
fn display_math() {
    let t = "$$ x^2 $$\n$$\n\\int_0^1\nf(x)\n$$\nafter";
    let d = doc(t);
    let LineKind::Math { tex } = &d.lines[0].kind else { panic!("{:?}", d.lines[0].kind) };
    assert_eq!(s(t, tex), "x^2");
    assert_eq!(d.blocks[0].kind, BlockKind::Math { tex: "x^2".into() });
    assert_eq!(d.blocks[0].lines, 0..1);
    assert_eq!(d.lines[1].kind, LineKind::MathFence);
    let LineKind::Math { tex } = &d.lines[2].kind else { panic!() };
    assert_eq!(s(t, tex), "\\int_0^1");
    assert_eq!(d.lines[4].kind, LineKind::MathFence);
    assert_eq!(d.blocks[1].kind, BlockKind::Math { tex: "\\int_0^1\nf(x)".into() });
    assert_eq!(d.blocks[1].lines, 1..5);
    assert_eq!(d.lines[5].kind, LineKind::Paragraph);

    // closing line with TeX before the `$$`
    let t = "$$\na +\nb $$";
    let d = doc(t);
    let LineKind::Math { tex } = &d.lines[2].kind else { panic!() };
    assert_eq!(s(t, tex), "b");
    assert_eq!(d.blocks[0].kind, BlockKind::Math { tex: "a +\nb".into() });
    // unclosed → paragraph
    let d = doc("$$\nx = 1\n\ntext");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[1].kind, LineKind::Paragraph);
    assert!(d.blocks.is_empty());
}

#[test]
fn block_comments() {
    let t = "%%\nA block comment.\n%%\n%% opening text\nmiddle\nend %%\nVisible %%inline%% text";
    let d = doc(t);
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
    let d = doc("%% never closed\nnext");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert!(d.lines[0].inlines.is_empty());
    // same-line closing → inline comment, not a block
    let d = doc("%%inline%%\nx\n%%");
    assert_eq!(d.lines[0].kind, LineKind::Paragraph);
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Comment);
}

#[test]
fn tables() {
    let t = "| Feature | Status | Priority |\n| :------ | :----: | -------: |\n| **Tables** | ✅ | 2 |\n| [[Formatting]] | 🚧 | 3 |\nafter";
    let d = doc(t);
    let LineKind::TableRow { header: true, cells, pipes } = &d.lines[0].kind else { panic!() };
    let c: Vec<&str> = cells.iter().map(|c| s(t, c)).collect();
    assert_eq!(c, vec!["Feature", "Status", "Priority"]);
    assert_eq!(pipes.len(), 4);
    assert_eq!(s(t, &d.lines[0].content), "Feature | Status | Priority");
    assert_eq!(d.lines[1].kind, LineKind::TableDelimiter);
    assert_eq!(d.blocks[0].kind, BlockKind::Table { aligns: vec![Align::Left, Align::Center, Align::Right] });
    assert_eq!(d.blocks[0].lines, 0..4);
    let LineKind::TableRow { header: false, cells, .. } = &d.lines[2].kind else { panic!() };
    assert_eq!(s(t, &cells[1]), "✅");
    assert_eq!(d.lines[2].inlines[0].kind, InlineKind::Strong);
    assert!(matches!(d.lines[3].inlines[0].kind, InlineKind::WikiLink { .. }));
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);
    assert_eq!(d.lines[4].block, None);

    // no outer pipes, default alignment
    let t = "Name | Value\n--- | ---\nalpha | 1\n\nbeta | 2";
    let d = doc(t);
    let LineKind::TableRow { cells, pipes, .. } = &d.lines[0].kind else { panic!() };
    assert_eq!(cells.iter().map(|c| s(t, c)).collect::<Vec<_>>(), vec!["Name", "Value"]);
    assert_eq!(pipes.len(), 1);
    assert_eq!(d.blocks[0].kind, BlockKind::Table { aligns: vec![Align::Default, Align::Default] });
    assert_eq!(d.blocks[0].lines, 0..3);
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);
}

#[test]
fn table_escaped_pipes_and_empty_cells() {
    let t = "| a \\| b | [[Note\\|alias]] |\n|---|---|\n| | x |\n||y|";
    let d = doc(t);
    let LineKind::TableRow { cells, pipes, .. } = &d.lines[0].kind else { panic!() };
    assert_eq!(cells.len(), 2);
    assert_eq!(s(t, &cells[0]), "a \\| b");
    assert_eq!(pipes.len(), 3);
    let inl = &d.lines[0].inlines;
    assert_eq!(inl[0].kind, InlineKind::Escape);
    assert_eq!(s(t, &inl[0].content), "|");
    let wl = inl.iter().find(|x| matches!(x.kind, InlineKind::WikiLink { .. })).unwrap();
    assert_eq!(wl.kind, InlineKind::WikiLink { target: "Note".into(), heading: None, embed: false });
    assert_eq!(s(t, &wl.content), "alias");
    // `| |` → empty cell one byte after the pipe; `||` → right after the pipe
    let LineKind::TableRow { cells, pipes, .. } = &d.lines[2].kind else { panic!() };
    assert_eq!(cells[0], pipes[0].end + 1..pipes[0].end + 1);
    let LineKind::TableRow { cells, pipes, .. } = &d.lines[3].kind else { panic!() };
    assert_eq!(cells[0], pipes[0].end..pipes[0].end);
    assert_eq!(s(t, &cells[1]), "y");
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
    let d = doc(t);
    assert_eq!(d.blocks[0].kind, BlockKind::Quote);
    assert_eq!(d.blocks[0].lines, 0..11);
    for l in &d.lines[..11] {
        assert_eq!(l.block, Some(0));
        assert!(l.quote.is_some());
    }
    let q = d.lines[0].quote.as_ref().unwrap();
    assert_eq!(q.depth, 1);
    assert_eq!(s(t, &q.range), "> ");
    assert_eq!(s(t, &d.lines[0].content), "A quote with *emphasis*.");
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Emphasis);
    assert_eq!(d.lines[2].quote.as_ref().unwrap().depth, 2);
    assert_eq!(s(t, &d.lines[2].quote.as_ref().unwrap().range), ">> ");
    assert_eq!(d.lines[3].quote.as_ref().unwrap().depth, 2);
    assert_eq!(d.lines[4].kind, LineKind::Blank);
    assert_eq!(d.lines[5].kind, LineKind::ListItem);
    assert_eq!(s(t, &d.lines[5].list.as_ref().unwrap().prefix), "- ");
    assert_eq!(d.lines[6].indent_level, 1);
    assert!(matches!(d.lines[7].kind, LineKind::Heading { level: 1, .. }));
    assert_eq!(d.lines[8].kind, LineKind::CodeFence { open: true, lang: "js".into() });
    assert_eq!(d.lines[9].kind, LineKind::Code);
    assert!(matches!(d.lines[10].kind, LineKind::CodeFence { open: false, .. }));
    assert!(d.lines[11].quote.is_none());
    assert_eq!(d.blocks.len(), 1, "code inside a quote has no block of its own");
    // a blank line ends the run (no lazy continuation)
    let d = doc("> a\n\n> b\nlazy");
    assert_eq!(d.blocks.len(), 2);
    assert!(d.lines[3].quote.is_none());
    // tables / math are not recognised in quotes
    let d = doc("> | a |\n> |---|\n> $$\n> x\n> $$");
    assert!(d.lines.iter().all(|l| l.kind == LineKind::Paragraph));
}

#[test]
fn callouts() {
    let t = "> [!TIP] Live preview\n> Callouts support **Markdown**.\n> > [!note]\n> > A nested note.\n> back\n\n> [!warning]- Folded by default\n> hidden\n\n> [!info]+\n\n> [!bad type] x";
    let d = doc(t);
    let LineKind::CalloutHeader { callout, fold, marker, title } = &d.lines[0].kind else { panic!() };
    assert_eq!(callout, "tip");
    assert_eq!(*fold, None);
    assert_eq!(s(t, marker), "[!TIP] ");
    assert_eq!(s(t, title), "Live preview");
    assert_eq!(d.blocks[0].kind, BlockKind::Callout { callout: "tip".into(), fold: None });
    assert_eq!(d.blocks[0].lines, 0..5);
    assert_eq!(d.lines[1].inlines[0].kind, InlineKind::Strong);
    // nested callout header + its own block; lines still point at the outer block
    let LineKind::CalloutHeader { callout, title, .. } = &d.lines[2].kind else { panic!("{:?}", d.lines[2].kind) };
    assert_eq!(callout, "note");
    assert!(title.is_empty());
    assert_eq!(d.lines[2].block, Some(0));
    assert_eq!(d.blocks[1].kind, BlockKind::Callout { callout: "note".into(), fold: None });
    assert_eq!(d.blocks[1].lines, 2..4);
    assert_eq!(d.lines[4].kind, LineKind::Paragraph);

    let LineKind::CalloutHeader { callout, fold, marker, title } = &d.lines[6].kind else { panic!() };
    assert_eq!((callout.as_str(), *fold), ("warning", Some('-')));
    assert_eq!(s(t, marker), "[!warning]- ");
    assert_eq!(s(t, title), "Folded by default");
    assert_eq!(d.blocks[2].kind, BlockKind::Callout { callout: "warning".into(), fold: Some('-') });

    let LineKind::CalloutHeader { fold, title, .. } = &d.lines[9].kind else { panic!() };
    assert_eq!(*fold, Some('+'));
    assert_eq!(title.clone(), d.lines[9].range.end..d.lines[9].range.end);
    assert_eq!(d.lines[11].kind, LineKind::Paragraph);
    assert_eq!(d.blocks[4].kind, BlockKind::Quote);
}

#[test]
fn embeds() {
    let t = "![[safire-logo.png|160]]\n  ![[img.png|300x200]]  \n![[Tables#Tables]]\n![alt|300](my%20pic.png)\n![alt](https://x.com/a%20b.png \"t\")\n![[a]] and text\n![x](y) ![z](w)";
    let d = doc(t);
    assert_eq!(
        d.lines[0].kind,
        LineKind::Embed { target: "safire-logo.png".into(), width: Some(160), height: None, wiki: true }
    );
    assert!(matches!(d.lines[0].inlines[0].kind, InlineKind::WikiLink { embed: true, .. }));
    assert_eq!(
        d.lines[1].kind,
        LineKind::Embed { target: "img.png".into(), width: Some(300), height: Some(200), wiki: true }
    );
    assert_eq!(s(t, &d.lines[1].content), "![[img.png|300x200]]");
    assert_eq!(d.lines[2].kind, LineKind::Embed { target: "Tables".into(), width: None, height: None, wiki: true });
    assert_eq!(
        d.lines[3].kind,
        LineKind::Embed { target: "my pic.png".into(), width: Some(300), height: None, wiki: false }
    );
    assert!(matches!(d.lines[3].inlines[0].kind, InlineKind::Image { .. }));
    assert_eq!(
        d.lines[4].kind,
        LineKind::Embed { target: "https://x.com/a%20b.png".into(), width: None, height: None, wiki: false }
    );
    assert_eq!(d.lines[5].kind, LineKind::Paragraph);
    assert_eq!(d.lines[6].kind, LineKind::Paragraph);
    // embeds inside callouts
    let d = doc("> [!info] Embedding\n> ![[Tables#Tables]]");
    assert!(matches!(d.lines[1].kind, LineKind::Embed { .. }));
    assert_eq!(d.lines[1].block, Some(0));
}

#[test]
fn footnote_definitions() {
    let t = "[^1]: Footnotes are *styled*.\n[^long-name]:x\n[^]: no\n[^a b]: no";
    let d = doc(t);
    let LineKind::FootnoteDef { label } = &d.lines[0].kind else { panic!() };
    assert_eq!(s(t, label), "[^1]: ");
    assert_eq!(s(t, &d.lines[0].content), "Footnotes are *styled*.");
    assert_eq!(d.lines[0].inlines[0].kind, InlineKind::Emphasis);
    let LineKind::FootnoteDef { label } = &d.lines[1].kind else { panic!() };
    assert_eq!(s(t, label), "[^long-name]:");
    assert_eq!(d.lines[2].kind, LineKind::Paragraph);
    assert_eq!(d.lines[3].kind, LineKind::Paragraph);
}

#[test]
fn utf8_offsets() {
    let t = "# Привет **мир** 🎉 #тег\n| Имя | Эмодзи |\n|---|---|\n| Ёж | 🦔 |\n- [ ] задача ==важно==";
    let d = doc(t);
    assert_eq!(s(t, &d.lines[0].content), "Привет **мир** 🎉 #тег");
    let inl = &d.lines[0].inlines;
    assert_eq!(inl[0].kind, InlineKind::Strong);
    assert_eq!(s(t, &inl[0].content), "мир");
    assert_eq!(inl[1].kind, InlineKind::Tag);
    assert_eq!(s(t, &inl[1].range), "#тег");
    let LineKind::TableRow { cells, .. } = &d.lines[3].kind else { panic!() };
    assert_eq!(s(t, &cells[0]), "Ёж");
    assert_eq!(s(t, &cells[1]), "🦔");
    assert_eq!(s(t, &d.lines[4].content), "задача ==важно==");
    assert_eq!(d.lines[4].inlines[0].kind, InlineKind::Highlight);
    assert_eq!(s(t, &d.lines[4].inlines[0].content), "важно");
}

// ----- inlines -----------------------------------------------------------------

#[test]
fn code_spans() {
    let t = "Use `let x = 42` for code";
    assert_eq!(spans(t), vec![(InlineKind::Code, "`let x = 42`".into(), "let x = 42".into())]);
    assert_eq!(marks(t, 0), vec!["`", "`"]);
    let t = "``code with ` backtick``";
    assert_eq!(spans(t)[0].2, "code with ` backtick");
    let t = "`` `a` ``";
    assert_eq!(spans(t)[0].2, "`a`");
    assert_eq!(marks(t, 0), vec!["`` ", " ``"]);
    assert_eq!(spans("` `")[0].2, " ");
    assert!(spans("`unclosed").is_empty());
    assert!(spans("``a`").is_empty());
    // code wins over everything inside it
    assert_eq!(kinds_of("`**a** [[b]] #c`"), vec![InlineKind::Code]);
    // escaped backtick can't open
    assert_eq!(kinds_of("\\`a`"), vec![InlineKind::Escape]);
}

#[test]
fn escapes() {
    let t = "Escaped: \\*not italic\\*.";
    let sp = spans(t);
    assert_eq!(sp.len(), 2);
    assert!(sp.iter().all(|x| x.0 == InlineKind::Escape && x.2 == "*"));
    assert_eq!(marks(t, 0), vec!["\\"]);
    assert_eq!(spans("a\\\\b")[0].2, "\\");
    assert!(spans("\\a").is_empty());
    assert_eq!(kinds_of("\\#notag \\[[x]]"), vec![InlineKind::Escape, InlineKind::Escape]);
}

#[test]
fn comments_and_math() {
    assert_eq!(spans("Visible %%hidden%% text"), vec![(InlineKind::Comment, "%%hidden%%".into(), "hidden".into())]);
    assert!(spans("%%unclosed").is_empty());
    let t = "Inline $\\sqrt{a^2+b^2}$ and";
    assert_eq!(spans(t), vec![(InlineKind::Math, "$\\sqrt{a^2+b^2}$".into(), "\\sqrt{a^2+b^2}".into())]);
    assert!(spans("$5 and $10").is_empty());
    assert!(spans("$x$1").is_empty());
    assert!(spans("$ x$").is_empty());
    assert!(spans("$x $").is_empty());
    assert!(spans("$$x$$").is_empty());
    assert_eq!(spans("$a\\$b$")[0].2, "a\\$b");
    assert_eq!(spans("$a$ and $b$").len(), 2);
    assert_eq!(kinds_of("$*a*$ *b*"), vec![InlineKind::Math, InlineKind::Emphasis]);
}

#[test]
fn wikilinks() {
    let t = "see [[Formatting]] now";
    let sp = spans(t);
    assert_eq!(sp[0].0, InlineKind::WikiLink { target: "Formatting".into(), heading: None, embed: false });
    assert_eq!(sp[0].2, "Formatting");
    assert_eq!(marks(t, 0), vec!["[[", "]]"]);
    let t = "[[Tables|table showcase]]";
    assert_eq!(spans(t)[0].2, "table showcase");
    assert_eq!(marks(t, 0), vec!["[[Tables|", "]]"]);
    let t = "[[Formatting#Inline code]]";
    assert_eq!(
        spans(t)[0].0,
        InlineKind::WikiLink { target: "Formatting".into(), heading: Some("Inline code".into()), embed: false }
    );
    assert_eq!(spans(t)[0].2, "Formatting#Inline code");
    let t = "[[Note#Head|Alias]]";
    assert_eq!(spans(t)[0].0, InlineKind::WikiLink { target: "Note".into(), heading: Some("Head".into()), embed: false });
    assert_eq!(spans(t)[0].2, "Alias");
    let t = "see ![[img.png|160]] here";
    assert_eq!(spans(t)[0].0, InlineKind::WikiLink { target: "img.png".into(), heading: None, embed: true });
    assert_eq!(marks(t, 0), vec!["![[img.png|", "]]"]);
    let t = "[[a [[b]]";
    assert_eq!(spans(t).len(), 1);
    assert_eq!(spans(t)[0].1, "[[b]]");
    assert!(spans("[[unclosed").is_empty());
    assert!(spans("[[]]").is_empty());
    assert_eq!(kinds_of("[[*not emphasis*]]").len(), 1);
}

#[test]
fn links_and_images() {
    let t = "[Obsidian help](https://help.obsidian.md) x";
    let sp = spans(t);
    assert_eq!(sp[0].0, InlineKind::Link { url: "https://help.obsidian.md".into() });
    assert_eq!(sp[0].2, "Obsidian help");
    assert_eq!(sp.len(), 1, "no bare URL inside the link destination");
    assert_eq!(marks(t, 0), vec!["[", "](https://help.obsidian.md)"]);
    assert_eq!(spans("[t](<a b> \"title\")")[0].0, InlineKind::Link { url: "a b".into() });
    assert_eq!(spans("[t](u \"title\")")[0].0, InlineKind::Link { url: "u".into() });
    assert_eq!(spans("[t](u 'title')")[0].0, InlineKind::Link { url: "u".into() });
    assert_eq!(spans("[t](a(b)c)")[0].0, InlineKind::Link { url: "a(b)c".into() });
    assert_eq!(spans("[a [b] c](u)")[0].2, "a [b] c");
    assert_eq!(spans("[](u)")[0].2, "");
    let sp = spans("[**bold** link](u)");
    assert_eq!(sp[0].0, InlineKind::Link { url: "u".into() });
    assert_eq!(sp[1].0, InlineKind::Strong);
    assert_eq!(sp[1].2, "bold");
    let t = "an ![alt text](pic.png) image";
    assert_eq!(spans(t)[0].0, InlineKind::Image { url: "pic.png".into() });
    assert_eq!(spans(t)[0].2, "alt text");
    assert_eq!(marks(t, 0), vec!["![", "](pic.png)"]);
    assert!(spans("[not a link] (u)").is_empty());
    assert!(spans("[x](u").is_empty());
    assert!(spans("[x](a b)").is_empty());
    assert_eq!(kinds_of("[#t](u)"), vec![InlineKind::Link { url: "u".into() }]);
    // emphasis can't pair across the link boundary
    assert_eq!(kinds_of("*a [b*](u)"), vec![InlineKind::Link { url: "u".into() }]);
    assert_eq!(kinds_of("*[a](u)*"), vec![InlineKind::Emphasis, InlineKind::Link { url: "u".into() }]);
}

#[test]
fn autolinks_html_urls() {
    assert_eq!(
        spans("<https://apple.com>"),
        vec![(InlineKind::Autolink { url: "https://apple.com".into() }, "<https://apple.com>".into(), "https://apple.com".into())]
    );
    assert_eq!(spans("<me@example.com>")[0].0, InlineKind::Autolink { url: "mailto:me@example.com".into() });
    assert_eq!(marks("<me@example.com>", 0), vec!["<", ">"]);
    let sp = spans("H<sub>2</sub>O and <br/> <span class=\"a>b\">x</span> <!-- c -->");
    let html: Vec<&str> = sp.iter().filter(|x| x.0 == InlineKind::Html).map(|x| x.1.as_str()).collect();
    assert_eq!(html, vec!["<sub>", "</sub>", "<br/>", "<span class=\"a>b\">", "</span>", "<!-- c -->"]);
    assert!(spans("a < b > c").is_empty());
    assert!(spans("1 <2").is_empty());
    let t = "see https://www.apple.com. and (https://en.wikipedia.org/wiki/Foo_(bar)) or (https://x.com)";
    let urls: Vec<String> = spans(t).into_iter().map(|x| x.1).collect();
    assert_eq!(urls, vec!["https://www.apple.com", "https://en.wikipedia.org/wiki/Foo_(bar)", "https://x.com"]);
    assert_eq!(spans("http://a.b/c?d=1&e=2")[0].0, InlineKind::Url { url: "http://a.b/c?d=1&e=2".into() });
    assert!(spans("xhttps://a.com").is_empty());
    assert!(spans("https://").is_empty());
    assert_eq!(kinds_of("**https://a.com**"), vec![InlineKind::Strong, InlineKind::Url { url: "https://a.com".into() }]);
}

#[test]
fn footnotes_inline() {
    let t = "text[^1] more";
    assert_eq!(spans(t), vec![(InlineKind::FootnoteRef, "[^1]".into(), "1".into())]);
    assert_eq!(marks(t, 0), vec!["[^", "]"]);
    let t = "note^[inline *em*] end";
    let sp = spans(t);
    assert_eq!(sp[0], (InlineKind::InlineFootnote, "^[inline *em*]".into(), "inline *em*".into()));
    assert_eq!(sp[1].0, InlineKind::Emphasis);
    assert_eq!(marks(t, 0), vec!["^[", "]"]);
    assert!(spans("[^ x]").is_empty());
    assert!(spans("^[]").is_empty());
}

#[test]
fn tags_and_block_ids() {
    let t = "Tags: #safire #project/active #2026plan";
    let tags: Vec<String> = spans(t).into_iter().map(|x| x.1).collect();
    assert_eq!(tags, vec!["#safire", "#project/active", "#2026plan"]);
    assert!(spans("#123 not a tag").is_empty());
    assert!(spans("a#b C# x").is_empty());
    assert_eq!(spans("(#tag)")[0].1, "#tag");
    assert_eq!(spans("#тег and #日本_語")[1].1, "#日本_語");
    assert_eq!(kinds_of("https://a.com/#frag"), vec![InlineKind::Url { url: "https://a.com/#frag".into() }]);
    assert_eq!(kinds_of("`#notag`"), vec![InlineKind::Code]);
    assert!(spans("# x").is_empty() || doc("# x").lines[0].inlines.is_empty());

    let t = "This paragraph has a block id. ^para-1";
    assert_eq!(spans(t), vec![(InlineKind::BlockId, "^para-1".into(), "^para-1".into())]);
    assert_eq!(spans("^abc")[0].0, InlineKind::BlockId);
    assert_eq!(spans("x ^abc  ")[0].1, "^abc");
    assert!(spans("E = mc^2").is_empty());
    assert!(spans("a ^b c").is_empty());
}

#[test]
fn emphasis_basics() {
    assert_eq!(spans("*a*"), vec![(InlineKind::Emphasis, "*a*".into(), "a".into())]);
    assert_eq!(marks("*a*", 0), vec!["*", "*"]);
    assert_eq!(spans("**a**"), vec![(InlineKind::Strong, "**a**".into(), "a".into())]);
    assert_eq!(spans("__a__")[0].0, InlineKind::Strong);
    assert_eq!(spans("_a_")[0].0, InlineKind::Emphasis);
    assert_eq!(spans("~~s~~"), vec![(InlineKind::Strike, "~~s~~".into(), "s".into())]);
    assert_eq!(spans("==h=="), vec![(InlineKind::Highlight, "==h==".into(), "h".into())]);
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
    let sp = spans("***a***");
    assert_eq!(sp[0], (InlineKind::Emphasis, "***a***".into(), "**a**".into()));
    assert_eq!(sp[1], (InlineKind::Strong, "**a**".into(), "a".into()));
    // **a*b*c** → strong containing emphasis
    let sp = spans("**a*b*c**");
    assert_eq!(sp[0], (InlineKind::Strong, "**a*b*c**".into(), "a*b*c".into()));
    assert_eq!(sp[1], (InlineKind::Emphasis, "*b*".into(), "b".into()));
    assert!(spans("snake_case_word").is_empty());
    assert!(spans("*not emphasis *").is_empty());
    assert!(spans("* not emphasis*").is_empty());
    assert_eq!(spans("a*b*c")[0].2, "b");
    assert!(spans("a_b_c").is_empty());
    let sp = spans("**bold with _italic inside_**");
    assert_eq!(sp[0].0, InlineKind::Strong);
    assert_eq!(sp[1], (InlineKind::Emphasis, "_italic inside_".into(), "italic inside".into()));
    let sp = spans("*a **b** c*");
    assert_eq!(sp[0].0, InlineKind::Emphasis);
    assert_eq!(sp[1].0, InlineKind::Strong);
    assert_eq!(kinds_of("*a `*` b*"), vec![InlineKind::Emphasis, InlineKind::Code]);
    assert_eq!(kinds_of("**a ~~b~~ ==c==**"), vec![InlineKind::Strong, InlineKind::Strike, InlineKind::Highlight]);
    // rule of 3
    assert_eq!(spans("*a**b*")[0].1, "*a**b*");
    // mismatched counts leave literal leftovers
    assert_eq!(spans("**a*")[0].1, "*a*");
    assert_eq!(spans("*a**")[0].1, "*a*");
    let t = "**Bold**, *italic*, ***bold italic***, ~~strikethrough~~, ==highlight==, ==🟢green highlight== and __underscored bold__.";
    let k = kinds_of(t);
    assert_eq!(
        k,
        vec![
            InlineKind::Strong,
            InlineKind::Emphasis,
            InlineKind::Emphasis,
            InlineKind::Strong,
            InlineKind::Strike,
            InlineKind::Highlight,
            InlineKind::Highlight,
            InlineKind::Strong
        ]
    );
}

#[test]
fn inline_precedence() {
    // comments hide everything inside
    assert_eq!(kinds_of("%%**a** [[b]]%%"), vec![InlineKind::Comment]);
    // math before wikilinks
    assert_eq!(kinds_of("$[[a]]$"), vec![InlineKind::Math]);
    // wikilinks before tags and emphasis
    assert_eq!(kinds_of("[[#h|*x*]]").len(), 1);
    // autolink before html
    assert!(matches!(kinds_of("<http://a.b>")[0], InlineKind::Autolink { .. }));
    // nothing on lines without trigger characters
    assert!(spans("just plain words here").is_empty());
}

// ----- whole documents -----------------------------------------------------------

fn sample_vault() -> Vec<(std::path::PathBuf, String)> {
    fn walk(dir: &std::path::Path, out: &mut Vec<(std::path::PathBuf, String)>) {
        let Ok(rd) = std::fs::read_dir(dir) else { return };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                walk(&p, out);
            } else if p.extension().is_some_and(|x| x == "md")
                && let Ok(t) = std::fs::read_to_string(&p)
            {
                out.push((p, t));
            }
        }
    }
    let mut out = Vec::new();
    walk(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../SampleVault"), &mut out);
    out.sort();
    out
}

#[test]
fn sample_vault_parses() {
    let notes = sample_vault();
    for (path, text) in &notes {
        let d = parse(text);
        check_invariants(text, &d);
        assert_eq!(d.lines.len(), text.split('\n').count(), "{path:?}");
    }
    if let Some((_, t)) = notes.iter().find(|(p, _)| p.ends_with("Formatting.md")) {
        let d = parse(t);
        assert!(d.blocks.iter().any(|b| matches!(b.kind, BlockKind::Math { .. })));
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Comment));
        let last = d.lines.iter().rev().find(|l| l.kind != LineKind::Blank).unwrap();
        assert_eq!(last.kind, LineKind::Hr);
    }
    if let Some((_, t)) = notes.iter().find(|(p, _)| p.ends_with("Welcome.md")) {
        let d = parse(t);
        assert_eq!(d.blocks[0].kind, BlockKind::Frontmatter);
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Callout { callout: "tip".into(), fold: None }));
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Code { lang: "swift".into(), closed: true }));
        assert!(d.lines.iter().any(|l| matches!(l.kind, LineKind::Embed { width: Some(160), .. })));
        assert!(d.lines.iter().any(|l| matches!(l.kind, LineKind::FootnoteDef { .. })));
    }
    if let Some((_, t)) = notes.iter().find(|(p, _)| p.ends_with("Tables.md")) {
        let d = parse(t);
        assert_eq!(d.blocks.iter().filter(|b| matches!(b.kind, BlockKind::Table { .. })).count(), 2);
    }
}

/// Small deterministic PRNG (xorshift64*).
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

const PIECES: &[&str] = &[
    "*", "**", "_", "__", "~", "~~", "=", "==", "`", "``", "$", "$$", "%", "%%", "[", "]", "[[", "]]", "(", ")", "!",
    "#", "^", "|", "\\", "<", ">", "-", "+", ":", ".", " ", " ", "  ", "\t", "\n", "\n", "\r", "a", "b", "word", "1",
    "x", "й", "Ж", "🎉", "é", "> ", "- ", "1. ", "```", "~~~", "---", "[!note]", "http://", "https://a.b/",
    "[ ]", "[x]", "{", "}", "/", "@", "&", "'", "\"", "<b>", "</b>", "<!--", "-->", "[^1]", "^[", "a@b.c", "..",
];

fn random_doc(rng: &mut Rng, max: usize) -> String {
    let len = rng.below(max) + 1;
    (0..len).map(|_| PIECES[rng.below(PIECES.len())]).collect()
}

#[test]
fn fuzz_no_panics() {
    let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
    for _ in 0..4000 {
        let t = random_doc(&mut rng, 120);
        let d = parse(&t);
        check_invariants(&t, &d);
        for l in &d.lines {
            let line = &t[l.range.clone()];
            let mut st = crate::HighlightState::default();
            for lang in ["rust", "python", "html", "css", "yaml", "toml", "json", "sh", "md", "x"] {
                let _ = crate::highlight_line(lang, line, &mut st);
            }
            let _ = crate::render_tex(line);
        }
    }
    // pathological single lines
    for t in [
        "`".repeat(5000),
        "*".repeat(5000),
        "[".repeat(5000),
        "[[".repeat(3000),
        "*a ".repeat(3000),
        "$a ".repeat(3000),
        "<a ".repeat(3000),
        "%%".repeat(3001),
        ">".repeat(400),
        "- ".repeat(500),
        "\t".repeat(100) + "- x",
        "[a](".repeat(2000),
        "^[".repeat(2000),
        "\n".repeat(1000),
        "%% open\n".repeat(500),
        "$$\n".repeat(501),
    ] {
        let d = parse(&t);
        check_invariants(&t, &d);
    }
}

#[test]
fn parse_timing() {
    let mut base: String = sample_vault().into_iter().map(|(_, t)| t + "\n\n").collect();
    base.push_str(
        "## Section with *emphasis*, **strong**, `code` and [[Links|aliases]]\n\n\
         A paragraph with ~~strike~~, ==highlight==, $x^2$, a [link](https://example.com) and #tags/nested.\n\
         Another line referencing [^1] and https://bare.example.org/path?q=1, with <kbd>K</kbd>. ^block-1\n\n\
         - [ ] task with **bold**\n  - nested _item_ with `code`\n    continuation text here\n1. ordered\n\n\
         > [!note] Callout title\n> Body with *text* and [[link]].\n\n\
         | a | b | c |\n|---|:-:|--:|\n| **x** | y | `z` |\n| 1 | 2 | 3 |\n\n\
         ```rust\nfn main() { println!(\"hi\"); }\n```\n\n$$\n\\frac{a}{b}\n$$\n\n%%\ncomment\n%%\n\n",
    );
    let mut text = String::new();
    while text.len() < 100 * 1024 {
        text.push_str(&base);
    }
    let d = parse(&text);
    check_invariants(&text, &d);
    let mut best = std::time::Duration::MAX;
    for _ in 0..10 {
        let t0 = std::time::Instant::now();
        let d = parse(&text);
        best = best.min(t0.elapsed());
        std::hint::black_box(d);
    }
    println!(
        "parse: {} KB, {} lines, {} blocks in {:.3} ms (best of 10, {} build)",
        text.len() / 1024,
        d.lines.len(),
        d.blocks.len(),
        best.as_secs_f64() * 1000.0,
        if cfg!(debug_assertions) { "debug" } else { "release" }
    );
    if !cfg!(debug_assertions) {
        assert!(best.as_millis() < 10, "parse too slow: {best:?}");
    }
}

