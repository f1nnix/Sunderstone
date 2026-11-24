// Swift KonijnEditorTests/CommandTests.swift, one for one.

mod common;

use common::{marked, opts, run, run_table, run_with};
use konijn_editor::{CaseChange, EditOptions, TextEdit, TextModel, map_offset};

// MARK: - Enter

#[test]
fn enter_continues_bullets() {
    assert_eq!(run("- one|", |m, o| m.newline(o)), "- one\n- |");
    assert_eq!(run("* one|", |m, o| m.newline(o)), "* one\n* |");
    assert_eq!(run("\t- one|", |m, o| m.newline(o)), "\t- one\n\t- |");
    assert_eq!(run("- o|ne", |m, o| m.newline(o)), "- o\n- |ne");
}

#[test]
fn enter_continues_tasks_unchecked() {
    assert_eq!(run("- [ ] a|", |m, o| m.newline(o)), "- [ ] a\n- [ ] |");
    assert_eq!(run("- [x] a|", |m, o| m.newline(o)), "- [x] a\n- [ ] |");
}

#[test]
fn enter_on_empty_item_ends_the_list() {
    assert_eq!(run("- a\n- |", |m, o| m.newline(o)), "- a\n|");
    assert_eq!(run("- a\n\t- |", |m, o| m.newline(o)), "- a\n- |");
    assert_eq!(run("> - |", |m, o| m.newline(o)), "> |");
}

#[test]
fn enter_numbers_and_renumbers() {
    assert_eq!(run("1. a|", |m, o| m.newline(o)), "1. a\n2. |");
    assert_eq!(run("3) a|", |m, o| m.newline(o)), "3) a\n4) |");
    assert_eq!(run("1. a|\n2. b\n3. c", |m, o| m.newline(o)), "1. a\n2. |\n3. b\n4. c");
    // Deeper items and blank lines are skipped; a higher level stops it.
    assert_eq!(run("1. a\n2. b|\n\t1. x\n\n3. c", |m, o| m.newline(o)), "1. a\n2. b\n\t1. |\n\t2. x\n\n3. c", "under an item with children: its first child");
    assert_eq!(run("1. a\n\t1. x|\n2. b\n\n3. c", |m, o| m.newline(o)), "1. a\n\t1. x\n\t2. |\n2. b\n\n3. c");
    assert_eq!(run("1. a|\n2. b\n\n3. c", |m, o| m.newline(o)), "1. a\n2. |\n3. b\n\n4. c");
}

#[test]
fn enter_before_the_marker_inserts_a_plain_newline() {
    assert_eq!(run("|- a", |m, o| m.newline(o)), "\n|- a");
}

#[test]
fn enter_in_quotes_and_callouts() {
    assert_eq!(run("> a|", |m, o| m.newline(o)), "> a\n> |");
    assert_eq!(run(">> a|", |m, o| m.newline(o)), ">> a\n>> |");
    assert_eq!(run("> a\n> |", |m, o| m.newline(o)), "> a\n|");
    assert_eq!(run("> [!note]|", |m, o| m.newline(o)), "> [!note]\n> |");
}

#[test]
fn enter_in_code() {
    assert_eq!(run("```\n  let a|\n```", |m, o| m.newline(o)), "```\n  let a\n  |\n```");
    // An unclosed fence closes itself.
    assert_eq!(run("```swift|", |m, o| m.newline(o)), "```swift\n|\n```");
    assert_eq!(run("  ~~~|", |m, o| m.newline(o)), "  ~~~\n  |\n  ~~~");
}

#[test]
fn enter_in_continuation_paragraphs() {
    assert_eq!(run("- a\n  b|", |m, o| m.newline(o)), "- a\n  b\n  |");
}

#[test]
fn soft_newline() {
    assert_eq!(run("- a|", |m, _| m.soft_newline()), "- a\n|");
}

// MARK: - Backspace / Delete

#[test]
fn backspace_at_item_content_start() {
    assert_eq!(run("- [ ] |x", |m, o| m.backspace(o)), "- |x");
    assert_eq!(run("- |x", |m, o| m.backspace(o)), "|x");
    assert_eq!(run("\t- |x", |m, o| m.backspace(o)), "- |x");
}

#[test]
fn backspace_at_quote_prefix_end() {
    assert_eq!(run("> |x", |m, o| m.backspace(o)), "|x");
    assert_eq!(run("> > |x", |m, o| m.backspace(o)), "> |x");
}

#[test]
fn backspace_deletes_pairs() {
    assert_eq!(run("(|)", |m, o| m.backspace(o)), "|");
    assert_eq!(run("`|`", |m, o| m.backspace(o)), "|");
    assert_eq!(run("a|b", |m, o| m.backspace(o)), "|b");
    assert_eq!(run("|", |m, o| m.backspace(o)), "|");
}

#[test]
fn backspace_deletes_whole_graphemes() {
    assert_eq!(run("a👍🏽|", |m, o| m.backspace(o)), "a|");
    assert_eq!(run("é|", |m, o| m.backspace(o)), "|");
    assert_eq!(run("|🇺🇦x", |m, o| m.delete_forward(o)), "|x");
}

#[test]
fn delete_to_line_end_joins_at_the_end() {
    assert_eq!(run("ab|cd\nef", |m, _| m.delete_to_line_end()), "ab|\nef");
    assert_eq!(run("abcd|\nef", |m, _| m.delete_to_line_end()), "abcd|ef");
}

#[test]
fn word_deletion() {
    assert_eq!(run("one two|", |m, _| m.delete_word_left()), "one |");
    assert_eq!(run("one\n|two", |m, _| m.delete_word_left()), "|two");
    assert_eq!(run("|one two", |m, _| m.delete_word_right()), "| two");
}

// MARK: - Typing

#[test]
fn auto_pairs() {
    assert_eq!(run("|", |m, o| m.type_text("(", o)), "(|)");
    assert_eq!(run("|x", |m, o| m.type_text("(", o)), "(|x");
    assert_eq!(run("|.", |m, o| m.type_text("[", o)), "[|].");
    assert_eq!(run("[|]", |m, o| m.type_text("[", o)), "[[|]]");
    assert_eq!(run("(|)", |m, o| m.type_text(")", o)), "()|");
    assert_eq!(run("|", |m, o| m.type_text("`", o)), "`|`");
    assert_eq!(run("``|", |m, o| m.type_text("`", o)), "```|");
    let no_pairs = EditOptions { auto_pair: false, ..opts() };
    assert_eq!(run_with("|", &no_pairs, '|', |m, o| m.type_text("(", o)), "(|");
}

#[test]
fn typing_wraps_the_selection() {
    assert_eq!(run("«word»", |m, o| m.type_text("*", o)), "*«word»*");
    assert_eq!(run("«word»", |m, o| m.type_text("(", o)), "(«word»)");
    assert_eq!(run("«word»", |m, o| m.type_text("x", o)), "x|");
}

#[test]
fn pipes_in_table_cells_are_escaped() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |";
    assert_eq!(run_table(t, |m, o| m.type_text("|", o)), "| a | b |\n| - | - |\n| c\\|‸ | d |");
    // Outside tables, a pipe is a pipe.
    assert_eq!(run_table("a‸", |m, o| m.type_text("|", o)), "a|‸");
}

// MARK: - Tab

#[test]
fn tab_indents_list_items_with_children() {
    assert_eq!(run("- a|\n\t- b\n- c", |m, o| m.tab(o)), "\t- a|\n\t\t- b\n- c");
    assert_eq!(run("- a\n\t- |b", |m, o| m.shift_tab(o)), "- a\n- |b");
    assert_eq!(run("a|", |m, o| m.tab(o)), "a\t|");
    // An insertion at the anchor pushes it right, as in the Rust editor.
    assert_eq!(run("«a\nb»", |m, o| m.tab(o)), "\t«a\n\tb»");
    assert_eq!(run("> - a|", |m, o| m.tab(o)), "> \t- a|");
}

#[test]
fn outdent_with_spaces() {
    let four = EditOptions { indent_unit: "    ".into(), ..opts() };
    assert_eq!(run_with("      - a|", &four, '|', |m, o| m.shift_tab(o)), "  - a|");
    assert_eq!(run_with("- a|", &four, '|', |m, o| m.tab(o)), "    - a|");
}

// MARK: - Tables

#[test]
fn table_navigation() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |";
    // Tab: the next cell's end; Shift-Tab: the previous cell's end.
    assert_eq!(run_table(t, |m, o| m.tab(o)), "| a | b |\n| - | - |\n| c | d‸ |");
    assert_eq!(
        run_table("| a | b |\n| - | - |\n| c | d‸ |", |m, o| m.shift_tab(o)),
        "| a | b |\n| - | - |\n| c‸ | d |"
    );
    // Enter: the same column of the next row; on the last row, a new row.
    assert_eq!(run_table("| a‸ | b |\n| - | - |\n| c | d |", |m, o| m.newline(o)), "| a | b |\n| - | - |\n| c‸ | d |");
    // (An empty cell's caret position is after the space next to its pipe.)
    assert_eq!(run_table(t, |m, o| m.newline(o)), "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |");
    // Tab in the last cell: the next row's first cell (a new row here).
    assert_eq!(
        run_table("| a | b |\n| - | - |\n| c | d‸ |", |m, o| m.tab(o)),
        "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |"
    );
}

#[test]
fn table_rows_and_columns() {
    let t = "| a | b |\n| - | - |\n| c‸ | d |";
    assert_eq!(run_table(t, |m, _| m.table_add_row()), "| a | b |\n| - | - |\n| c | d |\n| ‸  |   |");
    assert_eq!(run_table(t, |m, _| m.table_delete_row()), "| a | b |\n| - | - |‸");
    assert_eq!(run_table(t, |m, _| m.table_add_column()), "| a |     | b |\n| - | --- | - |\n| c | ‸    | d |");
    assert_eq!(run_table(t, |m, _| m.table_delete_column()), "| b |\n| - |\n| ‸d |");
    // The header and delimiter rows can't be deleted.
    assert_eq!(run_table("| a‸ | b |\n| - | - |", |m, _| m.table_delete_row()), "| a‸ | b |\n| - | - |");
}

#[test]
fn insert_table() {
    assert_eq!(
        run("|", |m, _| m.insert_table()),
        "| «Column 1» | Column 2 |\n| -------- | -------- |\n|          |          |\n"
    );
}

// MARK: - Formatting

#[test]
fn formatting_toggles() {
    assert_eq!(run("«word»", |m, _| m.bold()), "**«word»**");
    assert_eq!(run("**«word»**", |m, _| m.bold()), "«word»");
    assert_eq!(run("**wo|rd**", |m, _| m.bold()), "wo|rd");
    assert_eq!(run("|", |m, _| m.bold()), "**|**");
    assert_eq!(run("«x»", |m, _| m.inline_code()), "`«x»`");
    assert_eq!(run("«x»", |m, _| m.highlight()), "==«x»==");
}

#[test]
fn links() {
    assert_eq!(run("«https://a.b»", |m, _| m.insert_link()), "[|](https://a.b)");
    assert_eq!(run("«text»", |m, _| m.insert_link()), "[text](|)");
    assert_eq!(run("|", |m, _| m.insert_link()), "[|]()");
}

#[test]
fn headings() {
    assert_eq!(run("Title|", |m, _| m.set_heading(2)), "## Title|");
    assert_eq!(run("## Title|", |m, _| m.set_heading(2)), "Title|");
    assert_eq!(run("## Title|", |m, _| m.set_heading(1)), "# Title|");
    assert_eq!(run("## Title|", |m, _| m.set_heading(0)), "Title|");
    assert_eq!(run("- item|", |m, _| m.set_heading(1)), "- item|");
}

// MARK: - Tasks

#[test]
fn toggle_task() {
    assert_eq!(run("buy milk|", |m, o| m.toggle_task(o)), "- [ ] buy milk|");
    assert_eq!(run("- buy milk|", |m, o| m.toggle_task(o)), "- [ ] buy milk|");
    // Tasks without dates are only checked; with dates they get a done date.
    assert_eq!(run("- [ ] buy milk|", |m, o| m.toggle_task(o)), "- [x] buy milk|");
    assert_eq!(run("- [ ] pay 📅 2026-11-20|", |m, o| m.toggle_task(o)), "- [x] pay 📅 2026-11-20 ✅ 2026-11-16|");
    assert_eq!(run("- [x] pay 📅 2026-11-20 ✅ 2026-11-16|", |m, o| m.toggle_task(o)), "- [ ] pay 📅 2026-11-20|");
    assert_eq!(run("- [ ] a|\n- [ ] b", |m, o| m.toggle_task(o)), "- [x] a|\n- [ ] b");
}

#[test]
fn recurring_task_gets_its_next_occurrence() {
    let r = run("- [ ] water 🔁 every week 📅 2026-11-16|", |m, o| m.toggle_task(o));
    assert!(
        r.starts_with("- [ ] water 🔁 every week 📅 2026-11-23\n- [x] water 🔁 every week 📅 2026-11-16 ✅ 2026-11-16"),
        "{r:?}"
    );
}

// MARK: - Lines

#[test]
fn line_operations() {
    assert_eq!(run("a\nb|\nc", |m, _| m.move_line_up()), "b|\na\nc");
    assert_eq!(run("a|\nb\nc", |m, _| m.move_line_down()), "b\na|\nc");
    assert_eq!(run("a|\nb", |m, _| m.move_line_up()), "a|\nb");
    assert_eq!(run("a|\nb", |m, _| m.duplicate_line()), "a\na|\nb");
    assert_eq!(run("a\nb|\nc", |m, _| m.delete_line()), "a\n|c");
    assert_eq!(run("a\nb|", |m, _| m.delete_line()), "a|");
}

#[test]
fn copy_without_selection_copies_the_line() {
    let (t, s) = marked("one\ntw|o\nthree", '|');
    assert_eq!(TextModel::new(&t, s).copy_text(), "two\n");
}

#[test]
fn paste_url_over_selection_makes_a_link() {
    assert_eq!(run("«site»", |m, _| m.paste("https://example.com", false)), "[site](https://example.com)|");
    assert_eq!(run("«site»", |m, _| m.paste("https://example.com", true)), "https://example.com|");
    assert_eq!(run("|", |m, _| m.paste("a\r\nb", false)), "a\nb|");
}

#[test]
fn case_changes() {
    assert_eq!(run("«hello world»", |m, _| m.change_case(CaseChange::Upper)), "«HELLO WORLD»");
    assert_eq!(run("he|llo", |m, _| m.change_case(CaseChange::Capitalize)), "He|llo");
    assert_eq!(run("«ONE-two three»", |m, _| m.change_case(CaseChange::Capitalize)), "«One-Two Three»");
}

#[test]
fn offsets_shift_through_edits() {
    let edits = [TextEdit::new(0..0, "\t"), TextEdit::new(10..10, "\t")];
    assert_eq!(map_offset(5, &edits), 6);
    assert_eq!(map_offset(12, &edits), 14);
    let del = [TextEdit::new(2..4, "")];
    assert_eq!(map_offset(6, &del), 4);
    assert_eq!(map_offset(3, &del), 2);
}
