// Per-command cost on a 50 KB note, as an editor pays it over FFI: the
// whole text handed over, parsed, the command run. Prints the median and
// worst of each; `cargo test --release -p konijn-editor --test timing --
// --nocapture` for the real figures. In release builds a median over a
// millisecond fails (a guard against an accidental O(n²)).

use std::time::{Duration, Instant};

use konijn_editor::{CaseChange, Command, EditOptions, LocalDate, Selection, TextModel};

/// A note of every kind of line, about 50 KB.
fn note() -> String {
    let block = "## Section heading\n\
        A paragraph with **bold**, *emphasis*, `code`, a [[Wiki Link|alias]] and a [link](https://example.com). \
        It runs on for a while so the line is long, like real prose in a note, with #tags and ==highlights==.\n\
        \n\
        - first item\n\
        - [ ] a task 📅 2026-11-20\n\
        \t- nested item\n\
        1. one\n\
        2. two\n\
        3. three\n\
        \n\
        > a quote line\n\
        > another one\n\
        \n\
        | Name | Value |\n\
        | ---- | ----- |\n\
        | a    | 1     |\n\
        | b    | 2     |\n\
        \n\
        ```swift\n\
        let x = 1\n\
        print(x)\n\
        ```\n\
        \n";
    let mut s = String::from("---\ntags: [a, b]\n---\n\n");
    while s.len() < 50_000 {
        s.push_str(block);
    }
    s
}

fn time(f: impl Fn()) -> (Duration, Duration) {
    let mut runs: Vec<Duration> = (0..41)
        .map(|_| {
            let t = Instant::now();
            f();
            t.elapsed()
        })
        .collect();
    runs.sort();
    (runs[runs.len() / 2], runs[runs.len() - 1])
}

#[test]
fn commands_on_a_50_kb_note() {
    let text = note();
    let units: Vec<u16> = text.encode_utf16().collect();
    let options = EditOptions::new(LocalDate::new(2026, 11, 16).expect("a date"));
    // Carets in the middle of the note: in prose, a list item, a numbered
    // item, a table cell and the last table row.
    let mid = units.len() / 2;
    let find = |needle: &str| {
        let n: Vec<u16> = needle.encode_utf16().collect();
        (mid..units.len() - n.len()).find(|&i| units[i..i + n.len()] == n[..]).expect("in the note") + n.len()
    };
    let prose = find("It runs on");
    let item = find("- first item");
    let numbered = find("1. one");
    let cell = find("| a ");
    let last_row = find("| b    | 2");
    let cases: Vec<(&str, usize, Command)> = vec![
        ("type a letter", prose, Command::Type { text: "x".into() }),
        ("type (", prose, Command::Type { text: "(".into() }),
        ("backspace", prose, Command::Backspace),
        ("newline in prose", prose, Command::Newline),
        ("newline in a list", item, Command::Newline),
        ("newline renumbering", numbered, Command::Newline),
        ("tab in a list", item, Command::Indent),
        ("tab in a table", cell, Command::Indent),
        ("newline on a table's last row", last_row, Command::Newline),
        ("add table column", cell, Command::TableAddColumn),
        ("bold", prose, Command::Bold),
        ("toggle task", item, Command::ToggleTask),
        ("move line down", item, Command::MoveLineDown),
        ("delete word left", prose, Command::DeleteWordLeft),
        ("capitalize word", prose, Command::ChangeCase { change: CaseChange::Capitalize }),
        ("paste", prose, Command::Paste { text: "https://example.com".into(), plain: false }),
    ];
    println!("note: {} UTF-16 units, {} lines", units.len(), units.iter().filter(|&&u| u == 10).count() + 1);
    let (parse, _) = time(|| {
        let _ = konijn_markdown::parse_utf16(&units);
    });
    println!("{:<32} median {:>7.1} µs", "parse alone", parse.as_secs_f64() * 1e6);
    // With the text handed over and parsed, and with a parse the caller
    // already has (`with_document`): the command alone.
    let parsed = TextModel::with_document(units.clone(), konijn_markdown::parse_utf16(&units), Selection::default());
    let mut worst = Duration::ZERO;
    for (name, at, command) in &cases {
        let (median, max) = time(|| {
            let model = TextModel::from_utf16(units.clone(), Selection::caret(*at));
            let _ = model.run(command, &options);
        });
        let mut model = parsed.clone();
        model.selection = Selection::caret(*at);
        let (alone, _) = time(|| {
            let _ = model.run(command, &options);
        });
        worst = worst.max(median);
        println!(
            "{name:<32} median {:>7.1} µs  max {:>7.1} µs  parse given {:>6.1} µs",
            median.as_secs_f64() * 1e6,
            max.as_secs_f64() * 1e6,
            alone.as_secs_f64() * 1e6
        );
    }
    if !cfg!(debug_assertions) {
        assert!(worst < Duration::from_millis(1), "a command takes {worst:?} on a 50 KB note");
    }
}
