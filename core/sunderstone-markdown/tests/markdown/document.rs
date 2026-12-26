//! Port of `DocumentTests.swift`: whole documents (the highlight / TeX half
//! of the old Rust fuzz test lives in the `highlight` test target), plus a
//! 1 MB timing test (ignored by default).

use std::time::{Duration, Instant};

use sunderstone_markdown::tasks::{Priority, TaskLine, parse_task, plain_text};
use sunderstone_markdown::*;

use crate::support::*;

#[test]
fn sample_vault_parses() {
    let notes = sample_vault();
    assert!(!notes.is_empty(), "SampleVault not found at {}", sample_vault_root().display());
    for (path, text) in &notes {
        let d = parse(text);
        assert_eq!(invariant_violation(text, &d), None, "{path}");
        assert_eq!(d.lines.len(), text.encode_utf16().filter(|&c| c == 0x0A).count() + 1, "{path}");
    }
    if let Some((_, t)) = notes.iter().find(|n| n.0.ends_with("/Formatting.md")) {
        let d = parse(t);
        assert!(d.blocks.iter().any(|b| is_math(&b.kind)));
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Comment));
        let last = d.lines.iter().rev().find(|l| l.kind != LineKind::Blank);
        assert_eq!(last.map(|l| &l.kind), Some(&LineKind::Hr));
    }
    if let Some((_, t)) = notes.iter().find(|n| n.0.ends_with("/Welcome.md")) {
        let d = parse(t);
        assert_eq!(d.blocks[0].kind, BlockKind::Frontmatter);
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Callout { callout: "tip".into(), fold: None }));
        assert!(d.blocks.iter().any(|b| b.kind == BlockKind::Code { lang: "swift".into(), closed: true }));
        assert!(d.lines.iter().any(|l| matches!(l.kind, LineKind::Embed { width: Some(160), .. })));
        assert!(d.lines.iter().any(|l| footnote_label(&l.kind).is_some()));
    }
    if let Some((_, t)) = notes.iter().find(|n| n.0.ends_with("/Tables.md")) {
        let d = parse(t);
        assert_eq!(d.blocks.iter().filter(|b| is_table(&b.kind)).count(), 2);
    }
}

#[test]
fn fuzz_no_crashes() {
    let mut rng = Rng { state: 0x9E37_79B9_7F4A_7C15 };
    let mut failures = Vec::new();
    for _ in 0..4000 {
        let t = random_doc(&mut rng, 120);
        let d = parse(&t);
        if let Some(v) = invariant_violation(&t, &d) {
            failures.push(v);
        }
        // Task and plain-text helpers must cope with any line too.
        for l in &d.lines {
            let line = slice(&t, &l.range);
            let _ = parse_task(&line);
            if let Some(mut tl) = TaskLine::parse(&line) {
                let _ = plain_text(&tl.description());
                tl.set_priority(Priority::High);
                tl.set_date(tasks::DateField::Due, LocalDate::new(2026, 1, 1));
                tl.set_block_id(Some("abc"));
                let _ = tl.complete(LocalDate::new(2026, 1, 2).unwrap());
            }
        }
        let _ = parse_properties(&t);
    }
    assert!(failures.is_empty(), "{} failures, first: {:?}", failures.len(), &failures[..failures.len().min(5)]);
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
        assert_eq!(invariant_violation(&t, &d), None);
    }
}

/// Text built from the sample vault plus a block exercising every construct
/// (the Swift `parseTiming` base).
fn timing_base() -> String {
    let mut base: String = sample_vault().into_iter().map(|(_, t)| t + "\n\n").collect();
    base += r#"## Section with *emphasis*, **strong**, `code` and [[Links|aliases]]

A paragraph with ~~strike~~, ==highlight==, $x^2$, a [link](https://example.com) and #tags/nested.
Another line referencing [^1] and https://bare.example.org/path?q=1, with <kbd>K</kbd>. ^block-1

- [ ] task with **bold**
  - nested _item_ with `code`
    continuation text here
1. ordered

> [!note] Callout title
> Body with *text* and [[link]].

| a | b | c |
|---|:-:|--:|
| **x** | y | `z` |
| 1 | 2 | 3 |

```rust
fn main() { println!("hi"); }
```

$$
\frac{a}{b}
$$

%%
comment
%%


"#;
    base
}

fn repeated(base: &str, bytes: usize) -> String {
    let mut text = String::with_capacity(bytes + base.len());
    while text.len() < bytes {
        text += base;
    }
    text
}

/// Best of `runs` parses of `units`, in milliseconds.
fn best_ms(units: &[u16], runs: usize) -> f64 {
    let mut best = Duration::MAX;
    for _ in 0..runs {
        let t0 = Instant::now();
        let d = parse_utf16(units);
        best = best.min(t0.elapsed());
        std::hint::black_box(d);
    }
    best.as_secs_f64() * 1000.0
}

fn build() -> &'static str {
    if cfg!(debug_assertions) { "debug" } else { "release" }
}

/// The old Rust `parse_timing` benchmark: ~100 KB built from the sample
/// vault.
#[test]
fn parse_timing() {
    let text = repeated(&timing_base(), 100 * 1024);
    let units = u16s(&text);
    let d = parse_utf16(&units);
    assert_eq!(invariant_violation(&text, &d), None);
    let best = best_ms(&units, 10);
    println!(
        "parse: {} KB, {} lines, {} blocks in {best:.3} ms (best of 10, {} build)",
        text.len() / 1024,
        d.lines.len(),
        d.blocks.len(),
        build()
    );
    if !cfg!(debug_assertions) {
        assert!(best < 50.0, "parse too slow: {best} ms");
    }
}

/// A generated 20,000-line note parses well within the editor's
/// per-keystroke budget (generous bound so debug builds pass too).
#[test]
fn twenty_thousand_lines() {
    let block = [
        "## Heading with **bold** and #tag",
        "A paragraph with *emphasis*, `code`, [[Wiki Link|alias]] and https://example.com/path.",
        "- [ ] Task ⏫ 🔁 every week ⏳ 2026-11-14 📅 2026-11-20 ^abc123",
        "  - nested item with ==highlight== and $x^2$",
        "    continuation text, Привет мир 🎉 日本語",
        "> [!note] Callout",
        "> Body with [link](https://x.y) and ~~strike~~.",
        "",
        "| a | b |",
        "|---|:-:|",
        "| **x** | `y` |",
        "",
        "```swift",
        "let x = 1 // **not bold**",
        "```",
        "Plain words without any markup at all to keep it realistic",
        "1. ordered item with [^1] footnote",
        "%%comment%% and <kbd>K</kbd> ^block-id",
        "---",
        "",
    ];
    let mut lines: Vec<&str> = Vec::with_capacity(20_000);
    while lines.len() < 20_000 {
        lines.extend_from_slice(&block);
    }
    let text = lines.join("\n");
    let units = u16s(&text);
    let _ = parse_utf16(&units); // warm up
    let t0 = Instant::now();
    let d = parse(&text);
    let elapsed = t0.elapsed();
    assert_eq!(d.lines.len(), 20_000);
    println!("parse: 20000 lines, {} K UTF-16 units in {elapsed:?}", units.len() / 1024);
    assert!(elapsed < Duration::from_secs(2), "parse too slow: {elapsed:?}");
    assert_eq!(invariant_violation(&text, &d), None);
}

// ----- added -------------------------------------------------------------------

/// Lone surrogates, garbage and huge lines given as raw UTF-16: no panic,
/// invariants hold.
#[test]
fn fuzz_utf16_garbage() {
    let mut rng = Rng { state: 0x0123_4567_89AB_CDEF };
    let alphabet: Vec<u16> = {
        let mut a = u16s("*_~=`$%[]()!#^|\\<>-+:. \t\n\r>xa1é🎉{}/@&'\"");
        a.extend_from_slice(&[0xD800, 0xDBFF, 0xDC00, 0xDFFF, 0xD83C, 0xDF89, 0xFE0F, 0xFFFD, 0x0000, 0x2028]);
        a
    };
    for _ in 0..3000 {
        let len = rng.below(200) + 1;
        let units: Vec<u16> = (0..len).map(|_| alphabet[rng.below(alphabet.len())]).collect();
        let d = parse_utf16(&units);
        if let Some(v) = invariant_violation_utf16(&units, &d) {
            panic!("{v}");
        }
        for l in &d.lines {
            let _ = tasks::parse_task_utf16(&units[l.range.clone()]);
        }
    }
    // Huge single lines (200K units) and many lines.
    let pieces: [&[u16]; 9] = [
        &u16s("**a "),
        &[0xD800, 0x2A, 0x2A],
        &u16s("[[x|"),
        &u16s("`` "),
        &u16s("https://a.b/("),
        &u16s("<!--"),
        &u16s("[a]("),
        &u16s("$a "),
        &u16s("^[x"),
    ];
    for p in pieces {
        let units: Vec<u16> = p.iter().copied().cycle().take(200_000).collect();
        let d = parse_utf16(&units);
        assert_eq!(invariant_violation_utf16(&units, &d), None);
    }
    // Superlinear in Swift and here (every `[a](` scans to the far `)`);
    // kept small.
    let mut units: Vec<u16> = u16s("[a](").into_iter().cycle().take(20_000).collect();
    units.push(0x29);
    let d = parse_utf16(&units);
    assert_eq!(invariant_violation_utf16(&units, &d), None);
    let mut many: Vec<u16> = Vec::new();
    for i in 0..50_000u32 {
        many.extend_from_slice(&u16s(if i % 2 == 0 { "> - [ ] x\n" } else { "|a|\n" }));
    }
    let d = parse_utf16(&many);
    assert_eq!(invariant_violation_utf16(&many, &d), None);
}

/// Parse timing on ~1 MB and on a typical 40 KB note. Run in release:
/// `cargo test --offline --release -p sunderstone-markdown -- --ignored --nocapture`.
#[test]
#[ignore]
fn parse_one_megabyte() {
    let base = timing_base();
    for (label, bytes, runs) in [("1 MB", 1024 * 1024, 10), ("40 KB", 40 * 1024, 200), ("20 KB", 20 * 1024, 200)] {
        let text = repeated(&base, bytes);
        let units = u16s(&text);
        let d = parse_utf16(&units);
        assert_eq!(invariant_violation_utf16(&units, &d), None);
        let best = best_ms(&units, runs);
        println!(
            "parse {label}: {} bytes UTF-8, {} UTF-16 units, {} lines, {} blocks in {best:.3} ms (best of {runs}, {} build)",
            text.len(),
            units.len(),
            d.lines.len(),
            d.blocks.len(),
            build()
        );
    }
}
