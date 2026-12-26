//! Port of `FuzzTests.swift`: the highlighter and TeX half of the old Rust
//! `fuzz_no_panics`, with the same PRNG, seed and pieces. A document is
//! split at `\n`, and every token list is checked for valid ranges.

use sunderstone_markdown::{HighlightState, highlight_line_utf16, render_tex};

use crate::support::*;

#[test]
fn fuzz_no_crashes() {
    let mut rng = Rng { state: 0x9E37_79B9_7F4A_7C15 };
    let langs = ["rust", "python", "html", "css", "yaml", "toml", "json", "sh", "md", "x"];
    let mut problems = Vec::new();
    for _ in 0..4000 {
        let doc = random_doc(&mut rng, 120);
        for line in lines(&doc) {
            let units = u16s(line);
            // As in the old Rust test: one state per line, shared by every
            // language.
            let mut st = HighlightState::default();
            for lang in langs {
                let tk = highlight_line_utf16(&units, lang, &mut st);
                if let Some(problem) = token_problem(&units, &tk) {
                    problems.push(format!("{lang}: {problem} in {line:?}"));
                }
            }
            if render_tex(line).contains('\n') {
                problems.push(format!("newline in TeX output for {line:?}"));
            }
        }
    }
    assert!(problems.is_empty(), "{:?}", &problems[..problems.len().min(5)]);
}

/// Every language over whole random documents, carrying state from line to
/// line the way the editor does.
#[test]
fn fuzz_blocks_in_every_language() {
    let mut rng = Rng { state: 0x1234_5678_9ABC_DEF1 };
    let langs = [
        "rust", "swift", "js", "ts", "python", "go", "c", "cpp", "java", "kotlin", "ruby", "php", "cs", "bash", "sql",
        "dataview", "json", "yaml", "toml", "html", "css", "scss", "md", "diff", "",
    ];
    let mut problems = Vec::new();
    for _ in 0..300 {
        let doc = random_doc(&mut rng, 200);
        let ls: Vec<Vec<u16>> = lines(&doc).into_iter().map(u16s).collect();
        for lang in langs {
            let mut st = HighlightState::default();
            for units in &ls {
                let tk = highlight_line_utf16(units, lang, &mut st);
                if let Some(problem) = token_problem(units, &tk) {
                    problems.push(format!("{lang}: {problem} in {:?}", String::from_utf16_lossy(units)));
                }
            }
        }
    }
    assert!(problems.is_empty(), "{:?}", &problems[..problems.len().min(5)]);
}

/// The pathological single lines from the old Rust fuzz test, plus lone
/// surrogates.
#[test]
fn pathological_lines() {
    let docs = [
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
        "/*".repeat(3000),
        "\"\"\"".repeat(2000),
        "🎉".repeat(3000),
    ];
    let langs = [
        "rust", "swift", "js", "python", "c", "ruby", "sh", "sql", "json", "yaml", "toml", "html", "css", "scss", "md",
        "diff", "x",
    ];
    for doc in &docs {
        for line in lines(doc) {
            let units = u16s(line);
            for lang in langs {
                let mut st = HighlightState::default();
                let tk = highlight_line_utf16(&units, lang, &mut st);
                assert_eq!(token_problem(&units, &tk), None, "{lang}");
            }
            let _ = render_tex(line);
        }
    }
    // Added: lone surrogates everywhere, in every language.
    let mut rng = Rng { state: 0xDEAD_BEEF_CAFE_F00D };
    let alphabet: Vec<u16> = {
        let mut a = u16s("'\"`/*#$@<>&;:{}[]()-+.0x1eé🎉 \t\\");
        a.extend_from_slice(&[0xD800, 0xDBFF, 0xDC00, 0xDFFF, 0xD83C, 0xDF89, 0x00A0, 0x2028]);
        a
    };
    for _ in 0..2000 {
        let len = rng.below(80) + 1;
        let units: Vec<u16> = (0..len).map(|_| alphabet[rng.below(alphabet.len())]).collect();
        for lang in langs {
            let mut st = HighlightState::default();
            for _ in 0..2 {
                let tk = highlight_line_utf16(&units, lang, &mut st);
                assert_eq!(token_problem(&units, &tk), None, "{lang} {units:?}");
            }
        }
        let _ = render_tex(&String::from_utf16_lossy(&units));
    }
}
