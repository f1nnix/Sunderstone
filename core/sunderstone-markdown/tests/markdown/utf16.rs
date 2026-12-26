//! Port of `UTF16Tests.swift`: ranges are UTF-16 offsets, as in `NSString`
//! / `NSRange`.

use sunderstone_markdown::*;

use crate::support::*;

/// The text of a UTF-16 range, the way `NSString.substring(with:)` reads it.
fn ns(text: &str, r: &std::ops::Range<usize>) -> String {
    slice(text, r)
}

fn ns_len(text: &str) -> usize {
    text.encode_utf16().count()
}

#[test]
fn cyrillic_offsets() {
    let t = "# Привет **мир**\nвторая строка";
    let d = doc(t);
    assert_eq!(d.lines[0].range, 0..16);
    assert_eq!(d.lines[0].content, 2..16);
    let strong = &d.lines[0].inlines[0];
    assert_eq!(strong.kind, InlineKind::Strong);
    assert_eq!(strong.range, 9..16);
    assert_eq!(strong.content, 11..14);
    assert_eq!(strong.marks, [9..11, 14..16]);
    assert_eq!(ns(t, &strong.content), "мир");
    assert_eq!(d.lines[1].range, 17..30);
    assert_eq!(ns(t, &d.lines[1].range), "вторая строка");
}

#[test]
fn emoji_offsets() {
    // 🎉 and 🦔 are surrogate pairs (two units each).
    let t = "🎉 **a** 🦔 #тег_1 [[Note|🦔]]";
    let d = doc(t);
    let inl = &d.lines[0].inlines;
    assert_eq!(
        inl.iter().map(|x| x.kind.clone()).collect::<Vec<_>>(),
        [InlineKind::Strong, InlineKind::Tag, wiki("Note", None, false)]
    );
    assert_eq!(inl[0].range, 3..8);
    assert_eq!(inl[1].range, 12..18);
    assert_eq!(ns(t, &inl[1].range), "#тег_1");
    assert_eq!(inl[2].content, 26..28);
    assert_eq!(ns(t, &inl[2].content), "🦔");
    assert_eq!(d.lines[0].range, 0..ns_len(t));
}

#[test]
fn cjk_offsets() {
    let t = "- [x] 日本語の**太字**テキスト ==強調==\n> [!note] 注意\n> 本文 `コード`";
    let d = doc(t);
    let l0 = &d.lines[0];
    assert_eq!(l0.list.as_ref().and_then(|l| l.task.as_ref()).map(|t| t.state), Some('x'));
    assert_eq!(l0.content, 6..27);
    assert_eq!(l0.inlines.iter().map(|x| ns(t, &x.content)).collect::<Vec<_>>(), ["太字", "強調"]);
    assert_eq!(l0.inlines[0].range, 10..16);
    assert_eq!(callout(&d.lines[1].kind).map(|c| ns(t, &c.3)).as_deref(), Some("注意"));
    assert_eq!(d.lines[2].inlines.iter().map(|x| ns(t, &x.content)).collect::<Vec<_>>(), ["コード"]);
    assert_eq!(d.blocks[0].range, 28..ns_len(t));
}

#[test]
fn astral_letters_in_tags_and_emphasis() {
    // 𝒜 (U+1D49C) is a letter outside the BMP: it continues a tag and
    // counts as alphanumeric for emphasis flanking.
    let t = "#𝒜b x*𝒜*y";
    let d = doc(t);
    let inl = &d.lines[0].inlines;
    assert_eq!(inl.iter().map(|x| x.kind.clone()).collect::<Vec<_>>(), [InlineKind::Tag, InlineKind::Emphasis]);
    assert_eq!(ns(t, &inl[0].range), "#𝒜b");
    assert_eq!(inl[0].range, 0..4);
    assert_eq!(ns(t, &inl[1].content), "𝒜");
}

#[test]
fn ns_string_and_utf16_entry_points() {
    let t = "# Заголовок 🎉\n- [ ] задача 📅 2026-11-20\n";
    let a = parse(t);
    // Swift's `NSString` entry point reads the same code units as `utf16:`.
    let units: Vec<u16> = t.encode_utf16().collect();
    assert_eq!(parse_utf16(&units), a);
    assert_eq!(parse_utf16(&u16s(t)), a);
    assert_eq!(a.lines.len(), 3);
    assert_eq!(a.lines[2].range, 42..42);
}
