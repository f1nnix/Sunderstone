// Editing commands as pure functions: "|" marks the caret, "«…»" a
// selection (anchor at the start), "‹…›" a reversed one, in both the input
// and the expectation (Swift CommandTests.swift helpers).
#![allow(dead_code)]

use konijn_editor::{EditOptions, EditPlan, LocalDate, Selection, TextModel, applying};

/// Parse a marked-up text into (text, selection).
pub fn marked(s: &str, caret: char) -> (String, Selection) {
    let mut out = String::new();
    let mut n = 0;
    let mut anchor: Option<usize> = None;
    let mut head: Option<usize> = None;
    for ch in s.chars() {
        match ch {
            c if c == caret => {
                head = Some(n);
                anchor = anchor.or(head);
            }
            '«' => anchor = Some(n),
            '»' => head = Some(n),
            '‹' => head = Some(n),
            '›' => anchor = Some(n),
            c => {
                out.push(c);
                n += c.len_utf16();
            }
        }
    }
    let h = head.unwrap_or(n);
    (out, Selection::new(anchor.unwrap_or(h), h))
}

pub fn render(text: &str, sel: Selection, caret: char) -> String {
    let mut u: Vec<u16> = text.encode_utf16().collect();
    if sel.is_empty() {
        let mut b = [0u16; 2];
        u.splice(sel.head..sel.head, caret.encode_utf16(&mut b).iter().copied());
    } else {
        let r = sel.range();
        u.splice(r.end..r.end, "»".encode_utf16());
        u.splice(r.start..r.start, "«".encode_utf16());
    }
    String::from_utf16_lossy(&u)
}

/// Run a command on marked input and render the result the same way.
pub fn run_with(
    input: &str,
    options: &EditOptions,
    caret: char,
    command: impl Fn(&TextModel, &EditOptions) -> EditPlan,
) -> String {
    let (text, sel) = marked(input, caret);
    let model = TextModel::new(&text, sel);
    match command(&model, options) {
        EditPlan::None => render(&text, sel, caret),
        EditPlan::Select { selection } => render(&text, selection, caret),
        EditPlan::Edit { edits, selection, .. } => render(&applying(&edits, &text), selection, caret),
    }
}

pub fn run(input: &str, command: impl Fn(&TextModel, &EditOptions) -> EditPlan) -> String {
    run_with(input, &opts(), '|', command)
}

/// Tables use "‸" for the caret, since "|" is their pipe.
pub fn run_table(input: &str, command: impl Fn(&TextModel, &EditOptions) -> EditPlan) -> String {
    run_with(input, &opts(), '‸', command)
}

pub fn today() -> LocalDate {
    LocalDate::new(2026, 11, 16).expect("a date")
}

pub fn opts() -> EditOptions {
    EditOptions::new(today())
}
