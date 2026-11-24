//! Blocks across notes: a focused block is a step of a window's history,
//! links to a block focus it, Copy Block Link gives it an id.

use super::*;
use crate::windows::FocusAnchor;

fn anchor(line: u32, text: &str) -> Option<FocusAnchor> {
    Some(FocusAnchor { line, text: text.into() })
}

#[test]
fn a_focused_block_is_a_step_back_and_links_focus_blocks() {
    let a = "- one\n\t- sub ^s1\n- two\npara ^p1\n## Plan\n";
    let mut shell = Shell::new(&[("A.md", a), ("B.md", "links\n")]);
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "A.md".into(), new_window: false }));
    let w = shell.window().id;
    let serial = shell.window().focus_serial;
    shell.send(Event::Window(w, WindowInput::Focus(anchor(0, "- one"))));
    assert_eq!(shell.window().focus, anchor(0, "- one"));
    assert!(shell.window().focus_serial > serial);
    // Back: the whole note again; Forward: the block.
    shell.send(Event::Window(w, WindowInput::Back));
    assert_eq!((shell.note_path().as_deref(), shell.window().focus), (Some("A.md"), None));
    shell.send(Event::Window(w, WindowInput::Forward));
    assert_eq!(shell.window().focus, anchor(0, "- one"));
    // Another note: no focus.
    shell.send(Event::Window(w, WindowInput::Open { path: "B.md".into(), new_window: false }));
    assert_eq!(shell.window().focus, None);
    // A link to an item's id focuses it…
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "A#^s1".into(), new_window: false }));
    assert_eq!((shell.note_path().as_deref(), shell.window().focus), (Some("A.md"), anchor(1, "- sub ^s1")));
    // …to a paragraph's, or a heading, puts the caret there.
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "A#^p1".into(), new_window: false }));
    assert_eq!(shell.window().focus, None);
    assert_eq!(shell.note().caret, Some(windows::line_offset(a, 4)));
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "A#plan".into(), new_window: false }));
    assert_eq!(shell.note().caret, Some(windows::line_offset(a, 5)));
    // Back steps through them (the caret's moves within the note are one step).
    shell.send(Event::Window(w, WindowInput::Back));
    assert_eq!(shell.window().focus, anchor(1, "- sub ^s1"));
    shell.send(Event::Window(w, WindowInput::Back));
    assert_eq!(shell.note_path().as_deref(), Some("B.md"));
}

#[test]
fn copy_block_link_gives_the_block_an_id_once() {
    let mut shell = Shell::new(&[("Day.md", "- one\n  more\n\t- sub\n- two ^t2\n")]);
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    shell.cmd("outline.copy-link");
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("outline.copy-link"));
    let n = shell.note();
    shell.send(Event::Editor(n.id, EditorInput::Run { command: "outline.copy-link".into(), text: (*n.text).clone(), seen: n.version, anchor: 1, head: 1 }));
    let text = (*shell.note().text).clone();
    let id = text.lines().nth(1).and_then(|l| l.rsplit_once(" ^")).map(|(_, id)| id.to_string()).expect("an id on its last own line");
    assert_eq!(text, format!("- one\n  more ^{id}\n\t- sub\n- two ^t2\n"));
    assert_eq!(shell.platform.last(), Some(&PlatformOp::WriteClipboard(format!("[[Day#^{id}]]"))));
    // A block with an id keeps it.
    let n = shell.note();
    let at = windows::line_offset(&text, 4) + 2;
    shell.send(Event::Editor(n.id, EditorInput::Run { command: "outline.copy-link".into(), text: text.clone(), seen: n.version, anchor: at, head: at }));
    assert_eq!(*shell.note().text, text);
    assert_eq!(shell.platform.last(), Some(&PlatformOp::WriteClipboard("[[Day#^t2]]".into())));
}
