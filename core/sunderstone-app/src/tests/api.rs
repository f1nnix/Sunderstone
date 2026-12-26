//! The second set of operations against the in-memory shell, with a fake
//! shell ([`FakeShell`]) that does what the core asks of it as the Mac's
//! does: it runs the commands of `run_request` (a core command gets the
//! editor's text and selection, `EditorInput::Run`) and says so, hands the
//! editor's unsent text over, and has an editor of its own that selects,
//! finds, inserts and focuses. A silent one never answers (timeouts).

use serde_json::{Value, json};

use super::bridge::{DAY as DAY_PAGE, bridge_vault, info, shell};
use super::*;
use crate::bridge::{self, BridgeEvent, EditorOp, EditorState, ShellRequest};
use crate::commands::{Focus, FocusArea, Owner};

/// A shell that does what the core asks of it.
#[derive(Debug, Default)]
pub(super) struct FakeShell {
    /// It never answers (a shell that hangs).
    pub silent: bool,
    seen_run: u64,
    seen_shell: u64,
    /// The commands it ran (`run_request`), in order.
    pub ran: Vec<String>,
    /// What it was asked (`shell_request`), in order.
    pub asked: Vec<ShellRequest>,
    /// Its editor's selection (UTF-16).
    pub sel: (u32, u32),
    /// Text typed in its editor and not handed over yet.
    pub unsent: Option<String>,
    /// The inspector, as last asked.
    pub inspector: Option<bool>,
}

/// The UTF-16 offsets where each line of `units` starts and ends.
fn lines_of(units: &[u16]) -> Vec<(u32, u32)> {
    let mut out = Vec::new();
    let mut start = 0;
    for (i, u) in units.iter().enumerate() {
        if *u == u16::from(b'\n') {
            out.push((start as u32, i as u32));
            start = i + 1;
        }
    }
    if start < units.len() {
        out.push((start as u32, units.len() as u32));
    }
    out
}

impl Shell {
    fn fake(&mut self) -> &mut FakeShell {
        self.fake.as_mut().expect("a fake shell")
    }

    /// What the fake shell does after every round of effects.
    pub(super) fn answer_requests(&mut self) {
        let Some(f) = self.fake.as_ref() else { return };
        if f.silent {
            return;
        }
        let (seen_run, seen_shell) = (f.seen_run, f.seen_shell);
        let v = self.view();
        if let Some((cmd, n)) = v.run_request.clone().filter(|(_, n)| *n != seen_run) {
            self.fake().seen_run = n;
            self.fake().ran.push(cmd.clone());
            // A core command on the editor's selection: the text goes with it.
            let note = v.windows.iter().find(|w| Some(w.id) == v.active_window).and_then(|w| w.note.clone());
            if let (Some(note), true) = (note, commands::spec(&cmd).is_some_and(|c| c.owner == Owner::Core)) {
                let (anchor, head) = self.fake().sel;
                self.send(Event::Editor(note.id, EditorInput::Run { command: cmd, text: (*note.text).clone(), seen: note.version, anchor, head }));
            }
            self.send(Event::ShellAnswered { serial: n, result: Ok(None) });
        }
        let v = self.view();
        if let Some((req, n)) = v.shell_request.clone().filter(|(_, n)| *n != seen_shell) {
            self.fake().seen_shell = n;
            self.fake().asked.push(req.clone());
            let result = match req {
                ShellRequest::Flush => {
                    self.hand_over();
                    Ok(None)
                }
                ShellRequest::Inspector { shown } => {
                    self.fake().inspector = Some(shown);
                    Ok(None)
                }
                ShellRequest::Editor { window, op } => self.fake_editor(window, op),
            };
            self.send(Event::ShellAnswered { serial: n, result });
        }
    }

    /// The editor's unsent text goes to the core.
    fn hand_over(&mut self) {
        if let Some(text) = self.fake().unsent.take() {
            let n = self.note();
            self.send(Event::Editor(n.id, EditorInput::TextChanged { text, seen: n.version }));
        }
    }

    fn fake_editor(&mut self, window: WindowId, op: EditorOp) -> Result<Option<EditorState>, String> {
        let v = self.view();
        let w = v.windows.iter().find(|w| w.id == window).cloned().ok_or("no such window")?;
        let note = w.note.clone().ok_or("no note")?;
        let text = self.fake().unsent.clone().unwrap_or_else(|| (*note.text).clone());
        let units: Vec<u16> = text.encode_utf16().collect();
        let len = units.len() as u32;
        let (mut a, mut b) = (self.fake().sel.0.min(len), self.fake().sel.1.min(len));
        let lines = lines_of(&units);
        match op {
            EditorOp::Selection => {}
            EditorOp::SelectLine(n) => {
                let &(s, e) = lines.get(n as usize - 1).ok_or(format!("The note has {} lines", lines.len()))?;
                (a, b) = (s, e);
            }
            EditorOp::SelectRange { start, end } => {
                if end > len {
                    return Err(format!("The note is {len} long"));
                }
                (a, b) = (start, end);
            }
            EditorOp::Find(t) => {
                let want: Vec<u16> = t.to_lowercase().encode_utf16().collect();
                let low: Vec<u16> = text.to_lowercase().encode_utf16().collect();
                let at = |from: usize| (from..low.len().saturating_sub(want.len() - 1)).find(|i| low[*i..].starts_with(&want));
                let found = at(b as usize).or_else(|| at(0)).ok_or(format!("“{t}” isn’t in the note"))?;
                (a, b) = (found as u32, (found + want.len()) as u32);
            }
            EditorOp::Insert(t) => {
                let mut new: Vec<u16> = units[..a as usize].to_vec();
                new.extend(t.encode_utf16());
                new.extend(&units[b as usize..]);
                let caret = a + t.encode_utf16().count() as u32;
                self.fake().unsent = None;
                self.send(Event::Editor(note.id, EditorInput::TextChanged { text: String::from_utf16_lossy(&new), seen: note.version }));
                self.fake().sel = (caret, caret);
                return self.fake_editor(window, EditorOp::Selection);
            }
            EditorOp::Focus(0) => self.send(Event::Window(window, WindowInput::Focus(None))),
            EditorOp::Focus(line) => {
                let anchor = windows::FocusAnchor::of_line(&text, line as usize - 1).ok_or(format!("Line {line} isn’t a list item"))?;
                self.send(Event::Window(window, WindowInput::Focus(Some(anchor))));
            }
        }
        self.fake().sel = (a, b);
        self.send(Event::Editor(note.id, EditorInput::Select { anchor: a, head: b }));
        let line = units[..a as usize].iter().filter(|u| **u == u16::from(b'\n')).count() as u32 + 1;
        Ok(Some(EditorState { note: note.id, start: a, end: b, line, text: String::from_utf16_lossy(&units[a as usize..b as usize]) }))
    }

    fn code(&mut self, method: &str, params: Value) -> i64 {
        self.ask_core(method, params).expect_err(method).code
    }

    fn fails(&mut self, method: &str, params: Value) -> String {
        let e = self.ask_core(method, params).expect_err(method);
        assert_eq!(e.code, bridge::FAILED, "{method}: {e:?}");
        e.message
    }

    fn keyboard_in_editor(&mut self) {
        self.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    }
}

/// A shell whose bridge has no shell to ask (a runtime without a window).
fn windowless() -> Shell {
    let mut shell = Shell::new(&bridge_vault());
    let mut i = info(true, true);
    i.shell = false;
    shell.send(Event::Bridge(BridgeEvent::Ready(i)));
    shell
}

fn silent() -> Shell {
    let mut shell = shell();
    shell.fake().silent = true;
    shell
}

// ----- commands ----------------------------------------------------------------------

#[test]
fn app_commands_lists_the_palettes_commands_and_the_folders_skills() {
    let mut shell = shell();
    shell.put("/v/job/.claude/skills/review/SKILL.md", "---\nname: review\ndescription: Reviews.\n---\nSteps\n");
    shell.watch(true, &["job/.claude/skills/review/SKILL.md"]);
    shell.show_note("job/Spec.md");
    let list = shell.ok("app.commands", json!({}));
    let list = list["commands"].as_array().unwrap();
    let new_note = list.iter().find(|c| c["id"] == "file.new-note").unwrap();
    assert_eq!(new_note["title"], "File: New Note");
    assert_eq!((new_note["owner"].clone(), new_note["enabled"].clone(), new_note["keys"].clone()), (json!("core"), json!(true), json!(["cmd-n"])));
    assert_eq!(new_note["shortcut"], "⌘N");
    assert_eq!(list.iter().find(|c| c["id"] == "format.bold").unwrap()["owner"], "shell");
    assert!(list.iter().all(|c| c["id"] != "text.move-left"), "quiet commands aren't listed");
    let skill = list.iter().find(|c| c["id"] == "agent.skill:review").expect("the folder's skill");
    assert_eq!(skill["title"], "Skill: review");
    // The view's commands have it too (the Run Command action lists them).
    let v = shell.view();
    let c = v.commands.iter().find(|c| c.id == "agent.skill:review").expect("in the view");
    assert!(c.palette && c.enabled && c.menu.is_none() && c.keys.is_empty());
    // Elsewhere the folder's skills aren't offered.
    shell.show_note("Welcome.md");
    assert!(!shell.view().commands.iter().any(|c| c.id.starts_with("agent.skill:")));
}

#[test]
fn app_run_runs_core_commands_in_the_core() {
    let mut shell = shell();
    assert!(shell.view().sidebar.visible);
    assert_eq!(shell.ok("app.run", json!({ "command": "view.sidebar" })), json!({ "command": "view.sidebar", "ran": true }));
    assert!(!shell.view().sidebar.visible);
    shell.ok("app.run", json!({ "command": "file.new-tab" }));
    assert_eq!(shell.view().windows.len(), 2);
    assert!(shell.fake().ran.is_empty(), "nothing for the shell");
}

#[test]
fn app_run_hands_the_shells_commands_to_the_shell_and_waits_for_it() {
    let mut shell = shell();
    shell.show_note(DAY_PAGE);
    shell.keyboard_in_editor();
    assert_eq!(shell.ok("app.run", json!({ "command": "format.bold" })), json!({ "command": "format.bold", "ran": true }));
    assert_eq!(shell.fake().ran, ["format.bold"]);
    // A core command on the editor's selection goes there with its text.
    let text = shell.note().text.clone();
    let line = paths::utf16_len(&text[..text.find("call Bob").unwrap()]) as u32;
    shell.fake().sel = (line, line);
    shell.ok("app.run", json!({ "command": "daily.extract-block" }));
    assert_eq!(shell.fake().ran, ["format.bold", "daily.extract-block"]);
    assert!(shell.disk(DAY_PAGE).contains("- [ ] [[call Bob]]\n"), "{}", shell.disk(DAY_PAGE));
    assert_eq!(shell.disk("daily/call Bob.md"), "");

    // A shell that doesn't say it ran it: an error after a while.
    let mut shell = silent();
    shell.show_note(DAY_PAGE);
    shell.keyboard_in_editor();
    let id = shell.request_on(1, "app.run", json!({ "command": "format.italic" }));
    assert_eq!(shell.answer(id), None, "it waits for the shell");
    shell.advance(bridge::SHELL_RUN_MS);
    let e = shell.answer(id).unwrap().unwrap_err();
    assert!(e.message.contains("didn’t say it ran “Format: Italic”"), "{e:?}");
}

#[test]
fn app_run_says_why_a_command_cant_run() {
    let mut shell = shell();
    assert_eq!(shell.code("app.run", json!({ "command": "file.dance" })), bridge::INVALID_PARAMS);
    assert_eq!(shell.code("app.run", json!({})), bridge::INVALID_PARAMS);
    assert!(shell.fails("app.run", json!({ "command": "go.back" })).contains("nothing to go back to"));
    // The editor's commands need the keyboard in a note's text.
    let why = shell.fails("app.run", json!({ "command": "format.bold" }));
    assert!(why.contains("“Format: Bold” can’t run now") && why.contains("keyboard isn’t in the note’s editor"), "{why}");
    assert_eq!(shell.code("app.run", json!({ "command": "agent.skill:nope" })), bridge::INVALID_PARAMS);
    // No window to run the shell's commands in.
    let mut shell = windowless();
    shell.keyboard_in_editor();
    assert!(shell.fails("app.run", json!({ "command": "format.bold" })).contains("no window here"));
}

// ----- reading notes ------------------------------------------------------------------

#[test]
fn note_read_gives_what_the_editor_has_unsaved_edits_and_all() {
    let mut shell = shell();
    shell.show_note("Welcome.md");
    // Typed, not handed over yet; and the save is slow.
    shell.fake().unsent = Some("Hello\nand more\n".into());
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let read = shell.ok("note.read", json!({}));
    assert_eq!(read, json!({ "path": "Welcome.md", "abs_path": "/v/Welcome.md", "text": "Hello\nand more\n", "unsaved": true }));
    assert_eq!(shell.fake().asked, [ShellRequest::Flush]);
    shell.release();
    // A closed note: its file. By its name, its path, absolute.
    assert_eq!(shell.ok("note.read", json!({ "path": "Spec" }))["text"], "Spec\nline two\nline three\n");
    assert_eq!(shell.ok("note.read", json!({ "path": "/v/job/Spec.md" }))["path"], "job/Spec.md");
    assert!(shell.fails("note.read", json!({ "path": "nope" })).contains("There’s no note “nope”"));
    // Without a shell to ask: what the core has.
    let mut shell = windowless();
    shell.show_note("Welcome.md");
    shell.type_text("Typed\n");
    assert_eq!(shell.ok("note.read", json!({}))["text"], "Typed\n");
    // An editor that doesn't answer: what the core has, after a while.
    let mut shell = silent();
    shell.show_note("Welcome.md");
    let id = shell.request_on(1, "note.read", json!({}));
    assert_eq!(shell.answer(id), None);
    shell.advance(bridge::FLUSH_MS);
    assert_eq!(shell.answer(id).unwrap().unwrap()["text"], "Hello\n");
}

// ----- writing notes ------------------------------------------------------------------

#[test]
fn note_write_edits_an_open_note_and_writes_a_closed_one() {
    let mut shell = shell();
    shell.show_note("Welcome.md");
    let before = shell.note().version;
    let written = shell.ok("note.write", json!({ "path": "Welcome.md", "text": "Hi\nthere\n" }));
    assert_eq!(written, json!({ "path": "Welcome.md", "abs_path": "/v/Welcome.md", "created": false }));
    // The editor gets edits (its undo has them), and it's saved.
    let note = shell.note();
    assert_eq!((note.kind, note.text.as_str(), note.version > before), (ContentKind::Edit, "Hi\nthere\n", true));
    assert_eq!(merge::apply_edits("Hello\n", &note.edits), "Hi\nthere\n");
    assert_eq!(shell.disk("Welcome.md"), "Hi\nthere\n");
    // A closed note: the file, whole.
    shell.ok("note.write", json!({ "path": "Spec", "text": "New spec\n" }));
    assert_eq!(shell.disk("job/Spec.md"), "New spec\n");
    // A missing one is made, its folders too.
    let made = shell.ok("note.write", json!({ "path": "ideas/2026/Plan", "text": "Plan\n" }));
    assert_eq!(made, json!({ "path": "ideas/2026/Plan.md", "abs_path": "/v/ideas/2026/Plan.md", "created": true }));
    assert_eq!(shell.disk("ideas/2026/Plan.md"), "Plan\n");
    assert_eq!(shell.code("note.write", json!({ "path": "x.md" })), bridge::INVALID_PARAMS);
    assert_eq!(shell.code("note.write", json!({ "path": "job", "text": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(shell.code("note.write", json!({ "path": ".sunderstone/x", "text": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(shell.code("note.write", json!({ "path": "/elsewhere/x.md", "text": "x" })), bridge::INVALID_PARAMS);
}

#[test]
fn note_append_adds_a_paragraph_at_the_end() {
    let mut shell = shell();
    shell.show_note(DAY_PAGE);
    shell.ok("note.append", json!({ "path": DAY_PAGE, "text": "\n- [ ] buy milk\n\n" }));
    let expected = "# 2026-11-23\n- [ ] call Bob\n- [ ] write 😀 more\n\n- [ ] buy milk\n";
    assert_eq!(*shell.note().text, expected);
    assert_eq!(shell.note().kind, ContentKind::Edit);
    assert_eq!(shell.disk(DAY_PAGE), expected);
    shell.ok("note.append", json!({ "path": "Spec", "text": "Appended" }));
    assert_eq!(shell.disk("job/Spec.md"), "Spec\nline two\nline three\n\nAppended\n");
    assert!(shell.fails("note.append", json!({ "path": "Nope", "text": "x" })).contains("note create makes one"));
    assert_eq!(shell.code("note.append", json!({ "path": "Spec", "text": " \n" })), bridge::INVALID_PARAMS);
}

#[test]
fn note_create_makes_a_note_and_turns_down_one_that_is_there() {
    let mut shell = shell();
    let made = shell.ok("note.create", json!({ "path": "Inbox/Fresh", "text": "Fresh\n" }));
    assert_eq!((made["path"].clone(), made["created"].clone()), (json!("Inbox/Fresh.md"), json!(true)));
    assert_eq!(shell.disk("Inbox/Fresh.md"), "Fresh\n");
    shell.ok("note.create", json!({ "path": "Empty.md" }));
    assert_eq!(shell.disk("Empty.md"), "");
    assert!(shell.fails("note.create", json!({ "path": "Welcome" })).contains("exists already"));
    assert!(shell.fails("note.create", json!({ "path": "Inbox/Fresh.md" })).contains("exists already"));
}

// ----- renaming, the Trash, searching -------------------------------------------------

#[test]
fn note_rename_renames_and_rewrites_the_links() {
    let mut shell = shell();
    shell.put("/v/Links.md", "See [[Spec]] and [[Spec#line two|two]].\n");
    shell.watch(true, &["Links.md"]);
    let renamed = shell.ok("note.rename", json!({ "path": "job/Spec.md", "name": "Plan.md" }));
    assert_eq!(renamed, json!({ "path": "job/Plan.md", "abs_path": "/v/job/Plan.md", "from": "job/Spec.md" }));
    assert!(shell.exists("job/Plan.md") && !shell.exists("job/Spec.md"));
    assert_eq!(shell.disk("Links.md"), "See [[Plan]] and [[Plan#line two|two]].\n");
    shell.put("/v/job/Taken.md", "");
    shell.watch(true, &["job/Taken.md"]);
    let why = shell.fails("note.rename", json!({ "path": "job/Plan.md", "name": "Taken" }));
    assert!(why.contains("can’t be renamed “Taken”") && why.contains("A file with that name already exists"), "{why}");
    assert!(shell.fails("note.rename", json!({ "path": "Gone", "name": "X" })).contains("no note “Gone”"));
    assert_eq!(shell.code("note.rename", json!({ "path": "Welcome", "name": "a/b" })), bridge::INVALID_PARAMS);
}

#[test]
fn note_trash_moves_a_note_to_the_trash() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    assert_eq!(shell.ok("note.trash", json!({ "path": "Spec" })), json!({ "path": "job/Spec.md", "abs_path": "/v/job/Spec.md", "trashed": true }));
    assert_eq!(shell.trashed, ["/v/job/Spec.md"]);
    assert_ne!(shell.note_path().as_deref(), Some("job/Spec.md"), "its tab moved on");
    shell.no_trash = true;
    shell.read_only_dirs.push("/v".into());
    assert!(shell.fails("note.trash", json!({ "path": "Spec" })).contains("no note"));
}

#[test]
fn note_search_finds_words_in_the_text_or_names() {
    let mut shell = shell();
    let found = shell.ok("note.search", json!({ "query": "line two" }));
    assert_eq!(found["complete"], json!(true));
    let hit = &found["results"][0];
    assert_eq!((hit["path"].clone(), hit["title"].clone(), hit["line"].clone()), (json!("job/Spec.md"), json!("Spec"), json!(2)));
    assert_eq!(hit["snippet"], "line two");
    let titles = shell.ok("note.search", json!({ "query": "wlcm", "titles": true }));
    assert_eq!(titles["results"][0]["path"], "Welcome.md");
    let none = shell.ok("note.search", json!({ "query": "Hello", "folder": "job" }));
    assert_eq!(none["results"], json!([]));
    assert_eq!(shell.code("note.search", json!({ "query": "x", "folder": "nowhere" })), bridge::INVALID_PARAMS);
}

// ----- the editor ---------------------------------------------------------------------

#[test]
fn editor_ops_are_done_by_the_editor_itself() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let w = shell.window().id.0;
    let sel = shell.ok("editor.selection", json!({}));
    assert_eq!(sel, json!({ "window": w, "path": "job/Spec.md", "abs_path": "/v/job/Spec.md", "start": 0, "end": 0, "line": 1, "text": "", "truncated": false }));
    let line = shell.ok("editor.select", json!({ "line": 2 }));
    assert_eq!((line["start"].clone(), line["end"].clone(), line["text"].clone()), (json!(5), json!(13), json!("line two")));
    assert_eq!(shell.ok("app.state", json!({}))["selection"]["text"], "line two", "the core heard of it");
    let found = shell.ok("editor.select", json!({ "find": "LINE" }));
    assert_eq!((found["start"].clone(), found["line"].clone()), (json!(14), json!(3)), "the next one after the selection");
    assert_eq!(shell.ok("editor.select", json!({ "range": "0:4" }))["text"], "Spec");
    // Typing replaces the selection; the core gets the text.
    let typed = shell.ok("editor.insert", json!({ "text": "Plan" }));
    assert_eq!((typed["start"].clone(), typed["end"].clone()), (json!(4), json!(4)));
    assert_eq!(*shell.note().text, "Plan\nline two\nline three\n");
    assert_eq!(shell.disk("job/Spec.md"), "Plan\nline two\nline three\n");
    // Errors are the editor's.
    assert!(shell.fails("editor.select", json!({ "find": "nowhere" })).contains("isn’t in the note"));
    // The parameters are the core's.
    for bad in [json!({}), json!({ "line": 1, "find": "x" }), json!({ "line": 0 }), json!({ "range": "5:2" }), json!({ "range": "a:b" })] {
        assert_eq!(shell.code("editor.select", bad.clone()), bridge::INVALID_PARAMS, "{bad}");
    }
    // Focus: a list item alone, then the whole note again.
    shell.show_note(DAY_PAGE);
    shell.ok("editor.focus", json!({ "line": 2 }));
    assert_eq!(shell.window().focus.map(|f| f.text), Some("- [ ] call Bob".to_string()));
    assert!(shell.fails("editor.focus", json!({ "line": 1 })).contains("isn’t a list item"));
    shell.ok("editor.focus", json!({ "line": 0 }));
    assert_eq!(shell.window().focus, None);
    // Another window's editor, by its id.
    shell.ok("tab.new", json!({ "path": "Welcome" }));
    assert_eq!(shell.ok("editor.selection", json!({ "window": w }))["path"], DAY_PAGE);
}

#[test]
fn editor_ops_say_when_there_is_no_editor_to_ask() {
    let mut shell = shell();
    shell.show_note("Welcome.md");
    shell.cmd("view.reading");
    assert!(shell.fails("editor.selection", json!({})).contains("Reading view"));
    shell.cmd("view.reading");
    assert!(shell.fails("editor.selection", json!({ "window": 999 })).contains("no window 999"));
    shell.cmd("file.new-tab");
    assert!(shell.fails("editor.insert", json!({ "text": "x" })).contains("shows no note"));
    // No shell: no editor (Sunderstone on the Mac has one).
    let mut shell = windowless();
    assert!(shell.fails("editor.selection", json!({})).contains("no editor here"));
    // An editor that doesn't answer: an error after a while, and the next
    // request goes to the shell.
    let mut shell = silent();
    shell.show_note("Welcome.md");
    let first = shell.request_on(1, "editor.selection", json!({}));
    let second = shell.request_on(1, "editor.insert", json!({ "text": "x" }));
    assert!(matches!(shell.view().shell_request, Some((ShellRequest::Editor { op: EditorOp::Selection, .. }, _))), "one at a time");
    shell.advance(bridge::EDITOR_MS);
    assert!(shell.answer(first).unwrap().unwrap_err().message.contains("didn’t answer within 5 s"));
    assert!(matches!(shell.view().shell_request, Some((ShellRequest::Editor { op: EditorOp::Insert(_), .. }, _))), "then the next");
    shell.advance(bridge::EDITOR_MS);
    assert!(shell.answer(second).unwrap().is_err());
    assert_eq!(shell.view().shell_request, None);
    // A caller that went away takes its request with it.
    shell.request_on(8, "editor.selection", json!({}));
    let third = shell.request_on(9, "editor.selection", json!({}));
    shell.send(Event::Bridge(BridgeEvent::Closed(8)));
    assert!(shell.view().shell_request.is_some(), "the next one shows");
    shell.advance(bridge::EDITOR_MS);
    assert!(shell.answer(third).unwrap().is_err(), "its time ran from when it showed");
    assert_eq!(shell.view().shell_request, None);
}

// ----- panes ---------------------------------------------------------------------------

#[test]
fn pane_add_shows_any_note_beside_every_note() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let added = shell.ok("pane.add", json!({ "note": "Welcome" }));
    assert_eq!((added["path"].clone(), added["title"].clone()), (json!(".sunderstone/panes/Welcome.md"), json!("Welcome")));
    assert_eq!(shell.disk(".sunderstone/panes/Welcome.md"), "![[Welcome]]\n");
    let w = shell.window();
    assert_eq!(w.pane_request.and_then(|p| shell.view().panes.iter().find(|x| x.id == p).map(|x| x.path.clone())).as_deref(), Some(".sunderstone/panes/Welcome.md"));
    // Again: the same pane, chosen.
    let requests = shell.window().pane_requests;
    assert_eq!(shell.ok("pane.add", json!({ "note": "Welcome.md" }))["path"], ".sunderstone/panes/Welcome.md");
    assert_eq!(shell.window().pane_requests, requests + 1);
    assert!(shell.fails("pane.add", json!({ "note": "Nope" })).contains("no note “Nope”"));
}

#[test]
fn pane_move_and_show_follow_the_inspector() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let names = |shell: &Shell| {
        let w = shell.window();
        w.panes.iter().filter_map(|id| shell.view().panes.iter().find(|p| p.id == *id).map(|p| p.title.clone())).collect::<Vec<_>>()
    };
    assert_eq!(names(&shell), ["Job", "Day"]);
    assert!(shell.fails("pane.move", json!({ "pane": "job", "direction": "right" })).contains("pin “job/.sunderstone/panes/job.md”"));
    assert!(shell.fails("pane.move", json!({ "pane": "job", "direction": "left" })).contains("is the first pane already"));
    shell.ok("pane.pin", json!({ "pane": "day" }));
    shell.advance(10);
    assert_eq!(names(&shell), ["Day", "Job"]);
    let moved = shell.ok("pane.move", json!({ "pane": "job", "direction": "left" }));
    assert_eq!(moved["moved"], "left");
    shell.advance(10);
    assert_eq!(names(&shell), ["Job", "Day"]);
    assert!(shell.disk("job/.sunderstone/panes/job.md").contains("pinned: true"));
    assert_eq!(shell.code("pane.move", json!({ "pane": "job", "direction": "up" })), bridge::INVALID_PARAMS);
    // Show: chosen in the inspector.
    let shown = shell.ok("pane.show", json!({ "pane": "day" }));
    assert_eq!(shown["path"], ".sunderstone/panes/day.md");
    let day = shell.view().panes.iter().find(|p| p.title == "Day").unwrap().id;
    assert_eq!(shell.window().pane_request, Some(day));
    shell.show_note("Welcome.md");
    assert!(shell.fails("pane.show", json!({ "pane": "job" })).contains("doesn’t show"));
}

// ----- the sidebar, the inspector, windows and tabs -----------------------------------

#[test]
fn sidebar_and_inspector_show_and_hide() {
    let mut shell = shell();
    assert_eq!(shell.ok("sidebar.hide", json!({})), json!({ "sidebar": "hidden" }));
    assert!(!shell.view().sidebar.visible);
    shell.ok("sidebar.show", json!({}));
    assert!(shell.view().sidebar.visible);
    assert_eq!(shell.ok("inspector.hide", json!({})), json!({ "inspector": "hidden" }));
    assert_eq!(shell.fake().inspector, Some(false));
    shell.ok("inspector.show", json!({}));
    assert_eq!(shell.fake().inspector, Some(true));
    let mut shell = windowless();
    assert!(shell.fails("inspector.show", json!({})).contains("no window here"));
}

#[test]
fn windows_and_tabs_are_listed_focused_opened_and_closed() {
    let mut shell = shell();
    shell.show_note("Welcome.md");
    let first = shell.window().id.0;
    let tab = shell.ok("tab.new", json!({ "path": "job/Spec.md" }));
    assert_eq!(tab["new"], json!(true));
    let second = tab["window"].as_u64().unwrap();
    assert_eq!(shell.note_path().as_deref(), Some("job/Spec.md"));
    let list = shell.ok("window.list", json!({}));
    assert_eq!(list["active"], json!(second));
    let ids: Vec<u64> = list["windows"].as_array().unwrap().iter().map(|w| w["id"].as_u64().unwrap()).collect();
    assert_eq!(ids, [first, second], "in tab order");
    assert_eq!((list["windows"][0]["note"].clone(), list["windows"][0]["active"].clone()), (json!("Welcome.md"), json!(false)));
    // A note with a tab: that one comes forward.
    assert_eq!(shell.ok("tab.new", json!({ "path": "Welcome" })), json!({ "window": first, "path": "Welcome.md", "new": false }));
    shell.ok("window.focus", json!({ "window": second }));
    assert_eq!(shell.window().id.0, second);
    assert!(shell.fails("window.focus", json!({ "window": 4242 })).contains("no window 4242"));
    // An empty tab, then closed.
    let empty = shell.ok("tab.new", json!({}))["window"].as_u64().unwrap();
    assert_eq!(shell.view().windows.len(), 3);
    shell.ok("tab.close", json!({ "window": empty }));
    shell.ok("tab.close", json!({}));
    assert_eq!(shell.view().windows.len(), 1);
    assert!(shell.fails("tab.close", json!({})).contains("would quit Sunderstone"));
    assert!(shell.fails("tab.new", json!({ "path": "Nope" })).contains("no note “Nope”"));
}

// ----- days ---------------------------------------------------------------------------

#[test]
fn daily_ops_find_open_and_add_to_the_days_note() {
    let mut shell = shell();
    let path = shell.ok("daily.path", json!({}));
    assert_eq!(path, json!({ "path": DAY_PAGE, "abs_path": format!("/v/{DAY_PAGE}"), "link": "[[2026-11-23]]", "day": "2026-11-23", "exists": true }));
    let later = shell.ok("daily.path", json!({ "day": "2026-12-01" }));
    assert_eq!((later["path"].clone(), later["exists"].clone()), (json!("daily/2026-12-01.md"), json!(false)));
    assert_eq!(shell.code("daily.path", json!({ "day": "tomorrow" })), bridge::INVALID_PARAMS);
    // Added as it is, a paragraph of its own.
    let added = shell.ok("daily.add", json!({ "text": "Called Bob.\nAll good." }));
    assert_eq!((added["path"].clone(), added["link"].clone()), (json!(DAY_PAGE), json!("[[2026-11-23]]")));
    assert!(shell.disk(DAY_PAGE).ends_with("more\n\nCalled Bob.\nAll good.\n"), "{}", shell.disk(DAY_PAGE));
    shell.ok("daily.add", json!({ "text": "notes", "title": "  Call  with Ann ", "day": "2026-12-01" }));
    assert!(shell.disk("daily/2026-12-01.md").ends_with("Call with Ann\nnotes\n"), "{}", shell.disk("daily/2026-12-01.md"));
    assert_eq!(shell.code("daily.add", json!({ "text": "  " })), bridge::INVALID_PARAMS);
    // Opened: once it shows.
    let opened = shell.ok("daily.open", json!({ "day": "2026-12-01" }));
    assert_eq!(opened["path"], "daily/2026-12-01.md");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2026-12-01.md"));
    assert!(shell.view().captures.is_empty(), "the bridge's captures aren't the shell's");
}

// ----- agent runs ---------------------------------------------------------------------

#[test]
fn agent_ask_starts_a_run_and_waits_for_it_when_asked() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let run = shell.ok("agent.ask", json!({ "prompt": "Tidy up" }));
    assert_eq!((run["state"].clone(), run["folder"].clone(), run["prompt"].clone()), (json!("starting"), json!("job"), json!("Tidy up")));
    let id = run["id"].as_u64().unwrap();
    assert!(shell.agent_runs.iter().any(|(r, _)| *r == id), "started");
    assert_eq!(shell.ok("agent.runs", json!({}))["runs"][0]["id"], json!(id));
    assert_eq!(shell.ok("agent.cancel", json!({ "run": id })), json!({ "run": id, "cancelling": true }));
    assert!(shell.agent_cancels.contains(&id));
    assert!(shell.fails("agent.cancel", json!({ "run": 777 })).contains("no run 777"));

    // With wait: answered when it ends, with its result.
    let call = shell.request_on(2, "agent.ask", json!({ "prompt": "Sum up", "folder": "/v", "wait": true }));
    assert_eq!(shell.answer(call), None);
    let r = shell.view().runs[0].clone();
    assert_eq!(r.folder, "");
    shell.agent_running(&r);
    shell.agent_event(&r, AgentEvent::Line(r#"{"type":"result","subtype":"success","is_error":false,"result":"All summed up."}"#.into()));
    assert_eq!(shell.answer(call), None, "not before it ends");
    shell.agent_event(&r, AgentEvent::Exited { code: Some(0) });
    let done = shell.answer(call).unwrap().unwrap();
    assert_eq!((done["state"].clone(), done["result"].clone(), done["exit_code"].clone()), (json!("done"), json!("All summed up."), json!(0)));
    // Too long: an error; the run goes on.
    let call = shell.request_on(2, "agent.ask", json!({ "prompt": "Slow", "wait": true, "timeout": 5 }));
    shell.advance(5000);
    let e = shell.answer(call).unwrap().unwrap_err();
    assert!(e.message.contains("still running after 5 s"), "{e:?}");
    assert!(shell.view().runs[0].state == crate::agents::RunState::Starting);
    // What can't start says why.
    assert_eq!(shell.code("agent.ask", json!({})), bridge::INVALID_PARAMS);
    assert!(shell.ask_core("agent.ask", json!({ "prompt": "x", "skill": "nope" })).unwrap_err().message.contains("has no skill “nope”"));
    assert_eq!(shell.code("agent.ask", json!({ "prompt": "x", "folder": "nowhere" })), bridge::INVALID_PARAMS);
}
