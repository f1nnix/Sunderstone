// No panics on any input: random command sequences on random Markdown-ish
// text with emoji, combining marks, CRLF and lone surrogates, at random
// (also out-of-range) selections. Every plan must also be well formed:
// edits sorted apart, inside the text, the selection inside the result.

use konijn_editor::{
    CaseChange, Command, EditOptions, EditPlan, EditorCommands, LocalDate, Selection, TextEdit, TextModel,
    applying_utf16, map_offset, mark, unmark,
};

/// xorshift64*: deterministic, no dependency.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }

    fn pick<'a, T>(&mut self, xs: &'a [T]) -> &'a T {
        &xs[self.below(xs.len())]
    }
}

const PIECES: &[&str] = &[
    "- ",
    "* ",
    "+ ",
    "1. ",
    "12) ",
    "> ",
    ">> ",
    "[ ] ",
    "[x] ",
    "- [ ] ",
    "- [x] ",
    "|",
    " | ",
    "| a | b |\n| - | - |\n",
    "|---|:-:|",
    "---",
    "```",
    "```swift",
    "~~~",
    "$$",
    "%%",
    "# ",
    "## ",
    "###### ",
    "**",
    "*",
    "_",
    "~~",
    "==",
    "`",
    "``",
    "[[",
    "]]",
    "[[Note|alias]]",
    "[t](http://x.y)",
    "(",
    ")",
    "[",
    "]",
    "{",
    "}",
    "\n",
    "\n",
    "\n",
    "\r\n",
    "\r",
    "\t",
    "  ",
    "    ",
    " ",
    "a",
    "word",
    "Hello",
    "ΣΑΣ",
    "straße",
    "İ",
    "😀",
    "👍🏽",
    "🇺🇦",
    "👨‍👩‍👧",
    "e\u{301}",
    " \u{301}",
    "\u{1FEF}",
    "\u{037E}",
    "\u{0600}x",
    "📅 2026-11-20",
    "🔁 every week",
    "✅ 2026-11-16",
    "⏳ 2026-02-30",
    "🏁 delete",
    "^abc",
    "#tag",
    "> [!note]- T",
    "---\ntags: [a]\n---\n",
    "\\|",
    "\\",
    "https://example.com",
    "\u{2028}",
    "\u{3000}",
    "\u{A0}",
];

fn random_text(rng: &mut Rng) -> Vec<u16> {
    let mut u: Vec<u16> = Vec::new();
    for _ in 0..rng.below(40) {
        u.extend(rng.pick(PIECES).encode_utf16());
    }
    // Lone surrogates, also splitting pairs.
    for _ in 0..rng.below(3) {
        let at = rng.below(u.len() + 1);
        let s = if rng.below(2) == 0 { 0xD83D } else { 0xDE00 };
        u.insert(at, s);
    }
    u
}

fn random_offset(rng: &mut Rng, len: usize) -> usize {
    match rng.below(10) {
        0 => len + rng.below(5),
        1 => 0,
        2 => len,
        _ => rng.below(len + 1),
    }
}

fn random_command(rng: &mut Rng, len: usize) -> Command {
    let texts = ["(", ")", "[", "]", "`", "*", "|", "x", " ", "\n", "\r\n", "ab", "😀", "\u{1FEF}", "e\u{301}", ""];
    match rng.below(24) {
        0..=3 => Command::Type { text: rng.pick(&texts).to_string() },
        4 => Command::Newline,
        5 => Command::Backspace,
        6 => Command::DeleteForward,
        7 => Command::Indent,
        8 => Command::Outdent,
        9 => Command::SoftNewline,
        10 => Command::DeleteWordLeft,
        11 => Command::DeleteWordRight,
        12 => Command::DeleteToLineStart { row_start: random_offset(rng, len) },
        13 => Command::DeleteToLineEnd,
        14 => Command::Paste {
            text: rng.pick(&["https://a.b", "a\r\nb", " https://x.y/z \n", "😀"]).to_string(),
            plain: rng.below(2) == 0,
        },
        15 => Command::Cut,
        16 => {
            Command::ChangeCase { change: *rng.pick(&[CaseChange::Upper, CaseChange::Lower, CaseChange::Capitalize]) }
        }
        17 => Command::ClickCheckbox { box_start: random_offset(rng, len) },
        18 => Command::AcceptLink {
            name: rng.pick(&["Demo", "", "a|b", "😀"]).to_string(),
            start: random_offset(rng, len),
        },
        19 => Command::MoveWordLeft { extend: rng.below(2) == 0 },
        20 => Command::MoveWordRight { extend: rng.below(2) == 0 },
        21 => Command::SetHeading { level: rng.below(9) as u8 },
        _ => rng.pick(EditorCommands::all()).command.clone(),
    }
}

/// Edits apart and inside the text; the selection inside the result.
fn check(plan: &EditPlan, len: usize, context: &str) -> usize {
    match plan {
        EditPlan::None => len,
        EditPlan::Select { selection } => {
            assert!(selection.anchor <= len && selection.head <= len, "selection {selection:?} past {len}: {context}");
            len
        }
        EditPlan::Edit { edits, selection, .. } => {
            let mut sorted: Vec<&TextEdit> = edits.iter().collect();
            sorted.sort_by_key(|e| (e.start, e.end));
            for e in &sorted {
                assert!(e.start <= e.end && e.end <= len, "edit {e:?} outside 0..{len}: {context}");
            }
            for w in sorted.windows(2) {
                assert!(w[0].end <= w[1].start, "edits overlap {:?} {:?}: {context}", w[0], w[1]);
            }
            let new_len = edits.iter().fold(len as i64, |n, e| n + e.text_len() as i64 - e.len() as i64) as usize;
            assert!(
                selection.anchor <= new_len && selection.head <= new_len,
                "selection {selection:?} past {new_len}: {context}"
            );
            new_len
        }
    }
}

#[test]
fn random_command_sequences_never_panic() {
    let today = LocalDate::new(2026, 11, 16).expect("a date");
    // KONIJN_FUZZ_ROUNDS / KONIJN_FUZZ_SEED to fuzz longer.
    let rounds = std::env::var("KONIJN_FUZZ_ROUNDS").ok().and_then(|s| s.parse().ok()).unwrap_or(2000);
    let seed = std::env::var("KONIJN_FUZZ_SEED").ok().and_then(|s| s.parse().ok()).unwrap_or(0x9E37_79B9_7F4A_7C15);
    let mut rng = Rng(seed);
    for round in 0..rounds {
        let mut text = random_text(&mut rng);
        let mut options = EditOptions::new(today);
        options.auto_pair = rng.below(5) != 0;
        options.editing = rng.below(5) != 0;
        options.indent_unit = rng.pick(&["\t", "  ", "    ", "e\u{301}"]).to_string();
        let mut sel = Selection::new(random_offset(&mut rng, text.len()), random_offset(&mut rng, text.len()));
        for step in 0..25 {
            let command = random_command(&mut rng, text.len());
            let model = TextModel::from_utf16(text.clone(), sel);
            let context =
                format!("round {round} step {step} {command:?} on {:?} at {sel:?}", String::from_utf16_lossy(&text));
            let plan = model.run(&command, &options);
            let new_len = check(&plan, text.len(), &context);

            // The helpers the views call directly.
            let o = random_offset(&mut rng, text.len());
            let _ = (model.word_left(o), model.word_right(o), model.previous_boundary(o), model.next_boundary(o));
            let _ = (model.clamp(o), model.scalar_before(o), model.scalar_after(o), model.line_of(o));
            let _ = (model.copy_text(), model.cut(), model.in_table(), model.link_query(), model.table_cell(o));
            let _ = model.run_id(rng.pick(EditorCommands::all()).id, &options);

            match plan {
                EditPlan::None => {}
                EditPlan::Select { selection } => sel = selection,
                EditPlan::Edit { edits, selection, .. } => {
                    let _ = map_offset(o, &edits);
                    text = applying_utf16(&edits, &text);
                    assert_eq!(text.len(), new_len, "{context}");
                    sel = selection;
                }
            }
            if rng.below(4) == 0 {
                sel = Selection::new(random_offset(&mut rng, text.len()), random_offset(&mut rng, text.len()));
            }
        }
        let s = String::from_utf16_lossy(&text);
        let _ = unmark(&mark(&s, sel, "|"));
    }
}
