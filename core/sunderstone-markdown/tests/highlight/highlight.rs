//! Port of `HighlightTests.swift` (the tests of the old Rust
//! `highlight.rs`, plus non-ASCII cases that pin down UTF-16 offsets).

use sunderstone_markdown::TokenKind::{self, *};
use sunderstone_markdown::{HighlightState, highlight_line, highlight_line_utf16};

use crate::support::*;

#[test]
fn rust_tokens() {
    let l = r##"    pub fn render(&self) -> String { format!("# {}", self.title) } // done"##;
    assert!(has("rust", l, "pub", Keyword));
    assert!(has("rust", l, "fn", Keyword));
    assert!(has("rust", l, "render", Function));
    assert!(has("rust", l, "String", Type));
    assert!(has("rust", l, "format!", Function));
    assert!(has("rust", l, "\"# {}\"", TokenKind::String));
    assert!(has("rust", l, "title", Property));
    assert!(has("rust", l, "// done", Comment));
    assert!(has("rust", "#[derive(Debug, Clone)]", "#[derive(Debug, Clone)]", Attribute));
    assert!(has("rust", "let c = 'x'; fn f<'a>() {}", "'x'", TokenKind::String));
    assert!(has("rust", "let c = 'x'; fn f<'a>() {}", "'a", Attribute));
    assert!(has("rust", "let x = 0xFF_u8 + 1.5e3;", "0xFF_u8", Number));
    assert!(has("rust", "let x = 0xFF_u8 + 1.5e3;", "1.5e3", Number));
    assert!(has("rust", "for i in 0..10 {}", "0", Number));
    assert!(has("rust", "Some(x) => None,", "Some", Constant));
    assert!(has("rust", "const MAX_LEN: usize = 3;", "MAX_LEN", Constant));
}

#[test]
fn swift_python_js_go() {
    assert!(has("swift", "struct Note: Identifiable {", "Note", Type));
    assert!(has("swift", "    @State var title: String // name", "@State", Attribute));
    assert!(has("swift", "    let id = UUID()", "UUID", Type));
    assert!(has("swift", "    let x = MAX_SIZE", "MAX_SIZE", Constant));
    assert!(has("python", "def greet(name): # hi", "greet", Function));
    assert!(has("python", "def greet(name): # hi", "# hi", Comment));
    assert!(has("python", "x = None if True else 1", "None", Constant));
    assert!(has("py", "@app.route('/')", "@app", Attribute));
    assert!(has("js", "const x = `tpl ${a}` + 'b';", "`tpl ${a}`", TokenKind::String));
    assert!(has("javascript", "function foo() { return null; }", "foo", Function));
    assert!(has("ts", "interface Props { a: string }", "string", Type));
    assert!(has("go", "func main() { fmt.Println(\"hi\") }", "Println", Function));
    assert!(has("go", "var x int64 = 1", "int64", Type));
}

#[test]
fn other_languages() {
    assert!(has("c", "#include <stdio.h>", "#include", Attribute));
    assert!(has("c", "#include <stdio.h>", "<stdio.h>", TokenKind::String));
    assert!(has("cpp", "std::vector<int> v; // c", "int", Type));
    assert!(has("java", "@Override public void run() {}", "@Override", Attribute));
    assert!(has("kotlin", "fun main() { val x = 1 }", "main", Function));
    assert!(has("ruby", "def hello; puts :sym; end", ":sym", Constant));
    assert!(has("php", "$name = 'x';", "$name", Property));
    assert!(has("cs", "public class Foo { }", "Foo", Type));
    assert!(has("bash", "git commit -m \"msg\" --amend # c", "git", Function));
    assert!(has("bash", "git commit -m \"msg\" --amend # c", "--amend", Attribute));
    assert!(has("sh", "echo $HOME ${PATH}", "$HOME", Property));
    assert!(has("sh", "echo a#b # real", "# real", Comment));
    assert!(!has("sh", "echo a#b # real", "#b # real", Comment));
    assert!(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "SELECT", Keyword));
    assert!(has("sql", "select count(*) from t", "count", Function));
    assert!(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "-- c", Comment));
}

#[test]
fn data_formats() {
    let j = r#"{"key": "value", "n": -1.5, "ok": true}"#;
    assert!(has("json", j, r#""key""#, Property));
    assert!(has("json", j, r#""value""#, TokenKind::String));
    assert!(has("json", j, "-1.5", Number));
    assert!(has("json", j, "true", Constant));
    assert!(has("yaml", "  name: Sunderstone # app", "name", Property));
    assert!(has("yaml", "  name: Sunderstone # app", "# app", Comment));
    assert!(has("yml", "- item: 42", "42", Number));
    assert!(has("yaml", "enabled: yes", "yes", Constant));
    assert!(has("toml", "[package]", "package", Type));
    assert!(has("toml", "name = \"sunderstone\" # n", "name", Property));
    assert!(has("toml", "version = 2", "2", Number));
    assert!(has("html", r#"<a href="x">link</a>"#, "a", Tag));
    assert!(has("html", r#"<a href="x">link</a>"#, "href", Attribute));
    assert!(has("html", r#"<a href="x">link</a>"#, "\"x\"", TokenKind::String));
    assert!(has("xml", "<?xml version=\"1.0\"?>", "xml", Keyword));
    assert!(has("css", "  color: #fff; margin: 10px;", "color", Property));
    assert!(has("css", "  color: #fff; margin: 10px;", "#fff", Number));
    assert!(has("css", "  color: #fff; margin: 10px;", "10px", Number));
    assert!(has("css", ".note:hover {", ".note", Type));
    assert!(has("scss", "@media (max-width: 600px) {", "@media", Keyword));
    assert!(has("md", "# Title", "# Title", Keyword));
    assert!(has("markdown", "Use `code` and **bold** [[Link]]", "`code`", TokenKind::String));
    assert!(has("markdown", "Use `code` and **bold** [[Link]]", "**bold**", Type));
    assert!(has("diff", "+added line", "+added line", TokenKind::String));
    assert!(has("diff", "-removed", "-removed", Attribute));
    assert!(has("diff", "@@ -1,2 +1,3 @@ fn x", "@@ -1,2 +1,3 @@", Function));
}

#[test]
fn generic_fallback() {
    assert!(has("unknownlang", "x = \"s\" // c", "\"s\"", TokenKind::String));
    assert!(has("", "x = 42 # c", "42", Number));
    assert!(has("", "x = 42 # c", "# c", Comment));
    assert!(has("whatever", "a // c", "// c", Comment));
}

#[test]
fn multi_line_state() {
    let mut st = HighlightState::default();
    let mut tk = toks("rust", "let a = 1; /* start", &mut st);
    assert_eq!(tk.last(), Some(&t("/* start", Comment)));
    tk = toks("rust", "still /* nested */ comment", &mut st);
    assert_eq!(tk, [t("still /* nested */ comment", Comment)]);
    tk = toks("rust", "end */ let b = 2;", &mut st);
    assert_eq!(tk.first(), Some(&t("end */", Comment)));
    assert!(tk.contains(&t("let", Keyword)));
    assert_eq!(st, HighlightState::default());

    st = HighlightState::default();
    let _ = toks("python", "s = \"\"\"doc", &mut st);
    assert_eq!(toks("python", "middle # not a comment", &mut st), [t("middle # not a comment", TokenKind::String)]);
    tk = toks("python", "end\"\"\" + x", &mut st);
    assert_eq!(tk.first(), Some(&t("end\"\"\"", TokenKind::String)));

    st = HighlightState::default();
    let _ = toks("js", "const s = `line one", &mut st);
    tk = toks("js", "two` + 1", &mut st);
    assert_eq!(tk.first(), Some(&t("two`", TokenKind::String)));
    assert!(tk.contains(&t("1", Number)));

    st = HighlightState::default();
    let _ = toks("html", "<!-- a", &mut st);
    assert_eq!(toks("html", "b --> <p>", &mut st).first(), Some(&t("b -->", Comment)));
    st = HighlightState::default();
    let _ = toks("html", "<div", &mut st);
    assert!(toks("html", "  class=\"x\">", &mut st).contains(&t("class", Attribute)));

    st = HighlightState::default();
    let _ = toks("css", "/* a", &mut st);
    assert_eq!(toks("css", "b */ p {", &mut st).first(), Some(&t("b */", Comment)));
}

/// The old Rust `utf8_and_garbage`: odd and partial input in every
/// language never yields out-of-range, overlapping or pair-splitting
/// tokens.
#[test]
fn utf16_and_garbage() {
    let langs = [
        "rust", "swift", "js", "ts", "python", "go", "c", "cpp", "java", "kotlin", "ruby", "php", "cs", "bash", "json",
        "yaml", "toml", "sql", "html", "css", "scss", "md", "diff", "zzz",
    ];
    let lines = [
        "let имя = \"привет\"; // комментарий 🎉",
        "'",
        "\"",
        "`",
        "'\\",
        "/*",
        "*/",
        "<!--",
        "<",
        "<a",
        "&",
        "#",
        "#[",
        "$",
        "${",
        "@",
        "0x",
        ".5",
        "1e",
        "-",
        "--",
        "\\",
        "'é'",
        "'🎉",
        "#!/bin/sh",
        "a:b:c",
        "[[",
        "**",
        "@@",
        "\u{FEFF}x",
        "x\ty\r",
    ];
    for lang in langs {
        let mut st = HighlightState::default();
        for l in lines {
            check(l, &highlight_line(l, lang, &mut st));
        }
    }
}

// ----- beyond the old Rust tests ---------------------------------------------------

#[test]
fn non_ascii_offsets_are_utf16() {
    assert_eq!(
        ranges("rust", "let имя = \"привет\"; // комментарий 🎉"),
        [tok(0..3, Keyword), tok(8..9, Operator), tok(10..18, TokenKind::String), tok(18..19, Punctuation), tok(20..37, Comment)]
    );
    // The emoji is two code units, so everything after it shifts by two.
    assert_eq!(
        ranges("js", "const s = \"🎉\"; let n = 42;"),
        [
            tok(0..5, Keyword),
            tok(8..9, Operator),
            tok(10..14, TokenKind::String),
            tok(14..15, Punctuation),
            tok(16..19, Keyword),
            tok(22..23, Operator),
            tok(24..26, Number),
            tok(26..27, Punctuation),
        ]
    );
    assert_eq!(
        ranges("rust", "let c = 'é'; let d = '🎉';"),
        [
            tok(0..3, Keyword),
            tok(6..7, Operator),
            tok(8..11, TokenKind::String),
            tok(11..12, Punctuation),
            tok(13..16, Keyword),
            tok(19..20, Operator),
            tok(21..25, TokenKind::String),
            tok(25..26, Punctuation),
        ]
    );
    assert_eq!(ranges("yaml", "名前: 値 # コメント"), [tok(0..2, Property), tok(2..3, Punctuation), tok(6..12, Comment)]);
    assert_eq!(ranges("md", "# Заголовок"), [tok(0..11, Keyword)]);
    assert_eq!(
        ranges("html", "<p title=\"ü\">ñ &amp; ö</p>"),
        [
            tok(0..1, Punctuation),
            tok(1..2, Tag),
            tok(3..8, Attribute),
            tok(8..9, Operator),
            tok(9..12, TokenKind::String),
            tok(12..13, Punctuation),
            tok(15..20, Constant),
            tok(22..24, Punctuation),
            tok(24..25, Tag),
            tok(25..26, Punctuation),
        ]
    );
    assert_eq!(
        ranges("sh", "echo \"привет\" $ПУТЬ # к"),
        [tok(0..4, Function), tok(5..13, TokenKind::String), tok(14..19, Property), tok(20..23, Comment)]
    );
}

#[test]
fn non_ascii_identifiers() {
    assert_eq!(
        one("rust", "fn ψ<'α>() {}")[..4],
        [t("fn", Keyword), t("ψ", Function), t("<", Operator), t("'α", Attribute)]
    );
    let swift = one("swift", "let x = Жук(ЖЖ) + Ж");
    assert!(swift.contains(&t("Жук", Type)));
    assert!(swift.contains(&t("ЖЖ", Constant)));
    // A single capital is a type, like `T`; the old Rust byte-length check
    // made a lone non-ASCII capital a constant.
    assert!(swift.contains(&t("Ж", Type)));
    assert_eq!(
        one("swift", "let 日本 = \"東京\" // コメント"),
        [t("let", Keyword), t("=", Operator), t("\"東京\"", TokenKind::String), t("// コメント", Comment)]
    );
    assert_eq!(
        one("toml", "имя = \"значение\" # комм"),
        [t("имя", Property), t("=", Operator), t("\"значение\"", TokenKind::String), t("# комм", Comment)]
    );
    assert!(has("json", "{\"ключ\": \"значение\"}", "\"ключ\"", Property));
    assert!(has("sql", "SELECT имя FROM т WHERE x = 'é' -- к", "-- к", Comment));
    assert!(has("diff", "+добавлено", "+добавлено", TokenKind::String));
}

#[test]
fn non_ascii_multi_line_string() {
    let mut st = HighlightState::default();
    assert_eq!(toks("python", "s = \"\"\"Ünïcödé", &mut st).last(), Some(&t("\"\"\"Ünïcödé", TokenKind::String)));
    assert_eq!(toks("python", "still ✓ inside", &mut st), [t("still ✓ inside", TokenKind::String)]);
    assert_eq!(
        toks("python", "end\"\"\" + \"é\"", &mut st),
        [t("end\"\"\"", TokenKind::String), t("+", Operator), t("\"é\"", TokenKind::String)]
    );
    assert_eq!(st, HighlightState::default());
}

#[test]
fn css_important_after_unicode_space() {
    assert!(has("css", "color: red ! important;", "! important", Keyword));
    // The old Rust code ended this token 9 bytes after the ASCII whitespace,
    // i.e. inside `important`; here it always ends right after it.
    assert!(has("css", "color: red !\u{A0}important;", "!\u{A0}important", Keyword));
}

/// Token ranges index the line's UTF-16 code units directly (an `NSString`).
#[test]
fn ranges_are_ns_string_ranges() {
    let line = "let ключ = \"🎉 значение\"; // ✓ готово";
    let u = u16s(line);
    let mut st = HighlightState::default();
    let tk = highlight_line(line, "rust", &mut st);
    assert!(!tk.is_empty());
    for token in &tk {
        // `NSString.substring(with:)` decodes the same code units.
        let ns = std::string::String::from_utf16(&u[token.range.clone()]);
        assert!(ns.is_ok(), "{:?} splits a pair", token.range);
    }
    assert_eq!(tk.last().map(|x| std::string::String::from_utf16_lossy(&u[x.range.clone()])).as_deref(), Some("// ✓ готово"));
}

#[test]
fn utf16_entry_points_agree() {
    let line = "def f(x): return \"ünï\" # ✓";
    let (mut a, mut b, mut c) = (HighlightState::default(), HighlightState::default(), HighlightState::default());
    let units = u16s(line);
    let from_string = highlight_line(line, "python", &mut a);
    let from_vec = highlight_line_utf16(&units, "python", &mut b);
    let from_slice = highlight_line_utf16(&units[..], "python", &mut c);
    assert_eq!(from_string, from_vec);
    assert_eq!(from_string, from_slice);
}

#[test]
fn lone_surrogates_are_tolerated() {
    // A lone lead surrogate, then ` "a"`.
    let mut st = HighlightState::default();
    assert_eq!(
        highlight_line_utf16(&[0xD83C, 0x20, 0x22, 0x61, 0x22], "js", &mut st),
        [tok(2..5, TokenKind::String)]
    );
    let garbage: [&[u16]; 10] = [
        &[0xD800],
        &[0xDC00],
        &[0xDC00, 0xD800],
        &[0x27, 0xD800],
        &[0x27, 0xD83C, 0xDF89],
        &[0x24, 0xD800],
        &[0x40, 0xDFFF, 0x61],
        &[0x23, 0xD800, 0x20, 0x61],
        &[0x61, 0xD800, 0x62],
        &[0x3C, 0x61, 0x20, 0xD800, 0x3D],
    ];
    let langs = [
        "rust", "swift", "js", "python", "c", "ruby", "php", "sh", "sql", "json", "yaml", "toml", "html", "css", "scss",
        "md", "diff", "",
    ];
    for lang in langs {
        let mut st = HighlightState::default();
        for g in garbage {
            let tk = highlight_line_utf16(g, lang, &mut st);
            assert_eq!(token_problem(g, &tk), None, "{lang} {g:?}");
        }
    }
}

#[test]
fn language_names_are_trimmed_and_case_insensitive() {
    let line = "def f(): return None # c";
    assert_eq!(one("  Python\t", line), one("python", line));
    assert_eq!(one("PY", line), one("python", line));
    assert_eq!(one("Objective-C", "#include <x.h>"), one("c", "#include <x.h>"));
    // Unknown, non-ASCII or over-long names fall back to the generic rules.
    assert_eq!(one("питон", line), one("zzz", line));
    assert_eq!(one("averyveryverylongname", line), one("zzz", line));
}

#[test]
fn state_is_a_value() {
    let mut st = HighlightState::default();
    let _ = highlight_line("/* open", "c", &mut st);
    let saved = st;
    assert_ne!(saved, HighlightState::default());
    let _ = highlight_line("close */", "c", &mut st);
    assert_eq!(st, HighlightState::default());
    // Re-highlighting from a saved state gives the same result.
    let mut again = saved;
    assert_eq!(highlight_line("still */ int x;", "c", &mut again).first(), Some(&tok(0..8, Comment)));
    assert_ne!(saved, HighlightState::default());
    // The raw form round-trips (for storing per line across the FFI).
    assert_eq!(HighlightState::from_raw(saved.to_raw()), saved);
}
