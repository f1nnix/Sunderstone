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

#[test]
fn references_show_the_linking_blocks_live() {
    let mut shell = Shell::new(&[
        ("Topic.md", "# Topic\n"),
        ("A.md", "- talked about [[Topic]]\n\t- details\n- other\n"),
        ("B.md", "Plain line with [[topic#Head]]\n"),
        ("daily/2026-11-23/2026-11-23.md", "- the day\n"),
        ("Tasks.md", "- [x] shipped ✅ 2026-11-23\n- [ ] not today\n"),
    ]);
    let refs_of = |shell: &Shell| {
        let v = shell.view();
        let w = shell.window();
        w.panes.iter().filter_map(|id| v.panes.iter().find(|p| p.id == *id)).find(|p| p.path == crate::panes::REFERENCES).cloned()
    };
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Topic.md".into(), new_window: false }));
    let pane = refs_of(&shell).expect("a References pane");
    assert_eq!(pane.title, "References");
    let text = pane.text.clone().expect("its document");
    assert!(text.contains("**[[A]]**\n- talked about [[Topic]]\n\t- details\n"), "{text}");
    assert!(text.contains("**[[B]]**\nPlain line with [[topic#Head]]\n"), "{text}");
    assert!(!text.contains("other"), "{text}");
    // Its embeds edit the notes they show.
    let at = text.find("details").unwrap();
    let at = text[..at].encode_utf16().count() as u32;
    shell.send(Event::Pane(pane.id, PaneInput::Edit { seen: pane.version, edits: vec![merge::TextEdit { start: at, end: at, text: "more ".into() }] }));
    assert_eq!(shell.disk("A.md"), "- talked about [[Topic]]\n\t- more details\n- other\n");
    // Its own lines can't be edited, nor can it be closed.
    let pane = refs_of(&shell).unwrap();
    shell.send(Event::Pane(pane.id, PaneInput::Edit { seen: pane.version, edits: vec![merge::TextEdit { start: 2, end: 2, text: "x".into() }] }));
    assert_eq!(shell.platform.last(), Some(&PlatformOp::Beep));
    // A note no other links to has none.
    shell.send(Event::Window(w, WindowInput::Open { path: "Tasks.md".into(), new_window: false }));
    assert!(refs_of(&shell).is_none());
    // A day's page: the tasks dated its day.
    shell.send(Event::Window(w, WindowInput::Open { path: "daily/2026-11-23/2026-11-23.md".into(), new_window: false }));
    let text = refs_of(&shell).and_then(|p| p.text).expect("the day's references");
    assert!(text.contains("- [x] shipped ✅ 2026-11-23"), "{text}");
    assert!(!text.contains("not today"), "{text}");
}

#[test]
fn a_note_made_later_shows_in_references() {
    let mut shell = Shell::new(&[("Quote.md", "q\n"), ("Home.md", "h\n")]);
    shell.put("/v/Linker.md", "- see [[Quote]]\n\t- why\n");
    shell.watch(true, &["Linker.md"]);
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Quote.md".into(), new_window: false }));
    let v = shell.view();
    let found = shell.window().panes.iter().filter_map(|id| v.panes.iter().find(|p| p.id == *id)).any(|p| p.path == crate::panes::REFERENCES);
    assert!(found, "a References pane");
}

#[test]
fn references_outlive_a_scan_of_the_panes() {
    let mut shell = Shell::new(&[("Quote.md", "q\n"), ("Linker.md", "- see [[Quote]]\n")]);
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Quote.md".into(), new_window: false }));
    shell.put("/v/.konijn/panes/p.md", "a pane\n");
    shell.watch(true, &[".konijn/panes/p.md"]);
    let v = shell.view();
    let titles: Vec<String> = shell.window().panes.iter().filter_map(|id| v.panes.iter().find(|p| p.id == *id)).map(|p| p.title.clone()).collect();
    assert_eq!(titles, ["p", "References"]);
}
