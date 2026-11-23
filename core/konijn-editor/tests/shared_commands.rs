// Swift KonijnEditorTests/SharedCommandTests.swift, one for one: the editor
// commands both platforms share (EditorCommands), Bulleted List, and link
// completion's query and accept.

mod common;

use std::collections::HashSet;

use common::{marked, opts, run, run_with};
use konijn_editor::{EditorCommands, TextModel};

#[test]
fn editor_command_ids_are_unique_and_keep_their_shortcuts() {
    let ids: Vec<&str> = EditorCommands::all().iter().map(|c| c.id).collect();
    assert_eq!(ids.iter().collect::<HashSet<_>>().len(), ids.len());
    assert_eq!(EditorCommands::command("format.bold").map(|c| c.defaults), Some(&["cmd-b"][..]));
    assert_eq!(EditorCommands::command("format.toggle-task").map(|c| c.defaults), Some(&["cmd-l", "cmd-enter"][..]));
    assert_eq!(EditorCommands::command("format.heading-3").map(|c| c.action), Some("setHeading3:"));
    let table_only: Vec<_> = EditorCommands::table().iter().filter(|c| !c.in_table).collect();
    assert!(table_only.is_empty());
}

#[test]
fn editor_commands_make_their_edits() {
    let bold = EditorCommands::command("format.bold").expect("bold");
    assert_eq!(run_with("a «word» b", &opts(), '|', |m, o| bold.make(m, o)), "a **«word»** b");
    let h2 = EditorCommands::command("format.heading-2").expect("heading 2");
    assert_eq!(run_with("Title|", &opts(), '|', |m, o| h2.make(m, o)), "## Title|");
}

#[test]
fn bulleted_list_toggles_lines() {
    assert_eq!(run("one|", |m, _| m.toggle_list()), "- one|");
    assert_eq!(run("- one|", |m, _| m.toggle_list()), "one|");
    assert_eq!(run("- [ ] task|", |m, _| m.toggle_list()), "task|");
    assert_eq!(run("|", |m, _| m.toggle_list()), "- |");
    // Lines that aren't all items become items; blank lines between stay.
    assert_eq!(run("«a\n\n- b»", |m, _| m.toggle_list()), "- «a\n\n- b»");
    assert_eq!(run("«- a\n\n- b»", |m, _| m.toggle_list()), "«a\n\nb»");
    assert_eq!(run("# Head|", |m, _| m.toggle_list()), "# Head|");
}

#[test]
fn link_query_is_the_text_after_open_brackets() {
    fn query(s: &str) -> Option<String> {
        let (text, sel) = marked(s, '‸');
        TextModel::new(&text, sel).link_query().map(|q| q.text)
    }
    assert_eq!(query("See [[De‸").as_deref(), Some("De"));
    assert_eq!(query("See [[‸]]").as_deref(), Some(""));
    assert_eq!(query("See [[Demo]] ‸"), None);
    assert_eq!(query("See [[Demo|al‸"), None);
    assert_eq!(query("See [[Demo#He‸"), None);
    assert_eq!(query("[[a\nb‸"), None);
}

#[test]
fn accepting_a_link_keeps_alias_and_brackets() {
    fn accept(s: &str, name: &str) -> String {
        run_with(s, &opts(), '‸', |m, _| {
            let start = m.link_query().expect("a link query").start;
            m.accept_link(name, start)
        })
    }
    assert_eq!(accept("See [[de‸", "Demo"), "See [[Demo]]‸");
    assert_eq!(accept("See [[de‸]]", "Demo"), "See [[Demo]]‸");
    assert_eq!(accept("See [[‸|y]]", "Demo"), "See [[Demo‸|y]]");
    assert_eq!(accept("See [[x‸#Head]]", "Demo"), "See [[Demo‸#Head]]");
}
