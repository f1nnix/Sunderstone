//! Agents' panes end to end against the in-memory shell: finding them,
//! which window shows which, their order and frontmatter, live embeds and
//! the edits that go through them into the notes.

use super::*;
use crate::merge::{TextEdit, apply_edits};
use crate::panes::PaneInput;
use crate::paths::utf16_len;
use crate::view::PaneView;

const DAY: &str = "daily/2026-11-23.md";
const DAY_TEXT: &str = "---\ntags: daily\n---\n# 2026-11-23\n- [ ] call Bob ^a1b2\n- [ ] write\n\n## Log\nmorning\n";
const PROJECT: &str = "job/Project X.md";
const PROJECT_TEXT: &str = "# Project X\n\n## Tasks\n- [ ] ship it ^c3d4\n- [x] plan\n\n## Notes\nfree text\n";
const DAY_PANE: &str = ".sunderstone/panes/day.md";
const DAY_PANE_TEXT: &str = "---\ntitle: Картина дня\npinned: true\norder: 1\nicon: sun.max\n---\n**10:00** stand-up\n\n## Today\n![[daily/2026-11-23#^a1b2]]\n![[job/Project X#^c3d4]]\n\n[Rebuild](sunderstone://agent?skill=day-picture)\n";
const RUN_PANE: &str = ".sunderstone/panes/run.md";
const JOB_PANE: &str = "job/.sunderstone/panes/job.md";

fn pane_vault() -> Vec<(&'static str, &'static str)> {
    vec![
        ("Welcome.md", "Hello\n"),
        (DAY, DAY_TEXT),
        (PROJECT, PROJECT_TEXT),
        ("job/Spec.md", "---\nstatus: draft\n---\n\nSpec body\nmore\n"),
        ("img.png", "PNG"),
        (DAY_PANE, DAY_PANE_TEXT),
        (RUN_PANE, "Agent run\n"),
        (JOB_PANE, "---\ntitle: Job\n---\n![[Project X#Tasks]]\n"),
        (".git/.sunderstone/panes/x.md", "not a pane\n"),
    ]
}

/// The UTF-16 offset of `needle` in `text`.
fn at(text: &str, needle: &str) -> u32 {
    utf16_len(&text[..text.find(needle).unwrap_or_else(|| panic!("{needle:?} in {text:?}"))]) as u32
}

impl Shell {
    fn panes(&self) -> Vec<PaneView> {
        self.view().panes.iter().cloned().collect()
    }

    fn pane(&self, title: &str) -> PaneView {
        self.panes().into_iter().find(|p| p.title == title).unwrap_or_else(|| panic!("no pane {title}"))
    }

    fn pane_text(&self, title: &str) -> String {
        self.pane(title).text.map(|t| (*t).clone()).unwrap_or_default()
    }

    /// The titles of the panes the active window shows, in order.
    fn shown_panes(&self) -> Vec<String> {
        let panes = self.panes();
        self.window().panes.iter().filter_map(|id| panes.iter().find(|p| p.id == *id)).map(|p| p.title.clone()).collect()
    }

    fn send_pane(&mut self, title: &str, input: PaneInput) {
        let id = self.pane(title).id;
        self.send(Event::Pane(id, input));
    }

    /// The inspector replaces `old` with `new` in the pane's document, on
    /// the line with `line` in it.
    fn pane_edit(&mut self, title: &str, line: &str, old: &str, new: &str) {
        let p = self.pane(title);
        let text = (*p.text.unwrap()).clone();
        let from = text[..text.find(line).unwrap()].rfind('\n').map_or(0, |i| i + 1);
        let start = utf16_len(&text[..from]) as u32 + at(&text[from..], old);
        let edit = TextEdit { start, end: start + utf16_len(old) as u32, text: new.into() };
        self.send(Event::Pane(p.id, PaneInput::Edit { seen: p.version, edits: vec![edit] }));
    }

    fn show(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }

    fn beeps(&self) -> usize {
        self.platform.iter().filter(|p| **p == PlatformOp::Beep).count()
    }
}

// ----- finding them ------------------------------------------------------------------------

#[test]
fn panes_are_found_and_shown_by_the_notes_folder() {
    let mut shell = Shell::new(&pane_vault());
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    // The vault's panes everywhere: the pinned first, then the newest.
    assert_eq!(shell.shown_panes(), ["Картина дня", "run"]);
    let titles: Vec<String> = shell.panes().iter().map(|p| p.title.clone()).collect();
    assert_eq!(titles, ["Картина дня", "Job", "run"], "the folder's pane is known, the hidden folder's isn't");
    let day = shell.pane("Картина дня");
    assert_eq!((day.icon.as_deref(), day.pinned, day.order, day.scope.as_str()), (Some("sun.max"), true, Some(1.0), ""));
    assert_eq!(day.abs_path, format!("{ROOT}/{DAY_PANE}"));
    assert_eq!(shell.pane("Job").scope, "job");
    // A folder's panes while its notes (or its subfolders' notes) are open.
    shell.show("job/Spec.md");
    assert_eq!(shell.shown_panes(), ["Картина дня", "Job", "run"]);
    shell.show(DAY);
    assert_eq!(shell.shown_panes(), ["Картина дня", "run"]);
    // Pane files aren't notes of the tree.
    assert!(!shell.rows().iter().any(|r| r.contains("day")));
}

#[test]
fn panes_come_and_go_with_their_files() {
    let mut shell = Shell::new(&pane_vault());
    // An agent writes a new pane: the watcher says so.
    shell.put("/v/.sunderstone/panes/news.md", "---\ntitle: News\n---\nNothing new\n");
    shell.watch(true, &[".sunderstone/panes/news.md"]);
    assert_eq!(shell.shown_panes(), ["Картина дня", "News", "run"], "the newest unpinned first");
    assert_eq!(shell.pane_text("News"), "Nothing new\n");
    // It rewrites one: the document follows.
    let v = shell.pane("News").version;
    shell.put("/v/.sunderstone/panes/news.md", "---\ntitle: News!\n---\nSomething\n");
    shell.watch(false, &[".sunderstone/panes/news.md"]);
    assert_eq!(shell.pane_text("News!"), "Something\n");
    assert!(shell.pane("News!").version > v);
    // Removes one.
    shell.files.remove("/v/.sunderstone/panes/news.md");
    shell.watch(true, &[".sunderstone/panes/news.md"]);
    assert_eq!(shell.shown_panes(), ["Картина дня", "run"]);
    // A folder's pane without the watcher: the rescan every ten seconds.
    shell.put("/v/daily/.sunderstone/panes/days.md", "Days\n");
    shell.advance(10_000);
    shell.show(DAY);
    assert_eq!(shell.shown_panes(), ["Картина дня", "days", "run"], "the newest unpinned first");
}

// ----- live embeds ----------------------------------------------------------------------------

#[test]
fn embeds_show_blocks_sections_and_notes_as_they_are() {
    let mut shell = Shell::new(&pane_vault());
    let day = shell.pane("Картина дня");
    let text = (*day.text.clone().unwrap()).clone();
    assert_eq!(
        text,
        "**10:00** stand-up\n\n## Today\n- [ ] call Bob ^a1b2\n- [ ] ship it ^c3d4\n\n[Rebuild](sunderstone://agent?skill=day-picture)\n"
    );
    let embeds = &*day.embeds;
    assert_eq!(embeds.len(), 2);
    let bob = at(&text, "- [ ] call");
    assert_eq!((embeds[0].start, embeds[0].end), (bob, bob + utf16_len("- [ ] call Bob ^a1b2") as u32));
    assert_eq!(embeds[0].source.as_deref(), Some(DAY));
    assert_eq!((embeds[0].title.as_str(), embeds[0].link.as_str()), ("2026-11-23", "daily/2026-11-23#^a1b2"));
    assert_eq!((embeds[1].source.as_deref(), embeds[1].missing), (Some(PROJECT), false));
    assert_eq!((embeds[0].source_line, embeds[1].source_line), (Some(5), Some(4)), "where to open them");

    // A section, a whole note, missing notes and parts, and an image.
    shell.put(
        "/v/.sunderstone/panes/more.md",
        "---\npinned: true\norder: 5\n---\n![[Project X#Tasks]]\n![[Spec]]\n![[Nope]]\n![[Project X#Nothing]]\n![[img.png]]\n```\n![[Spec]]\n```\n",
    );
    shell.watch(true, &[".sunderstone/panes/more.md"]);
    let more = shell.pane("more");
    assert_eq!(
        *more.text.unwrap(),
        "## Tasks\n- [ ] ship it ^c3d4\n- [x] plan\nSpec body\nmore\n![[Nope]]\n![[Project X#Nothing]]\n![[img.png]]\n```\n![[Spec]]\n```\n"
    );
    let e: Vec<(Option<&str>, &str, bool)> = more.embeds.iter().map(|e| (e.source.as_deref(), e.title.as_str(), e.missing)).collect();
    assert_eq!(
        e,
        [(Some(PROJECT), "Project X", false), (Some("job/Spec.md"), "Spec", false), (None, "Nope", true), (Some(PROJECT), "Project X", true)]
    );
    // The missing ones' ranges hold the embeds as written.
    let t = shell.pane_text("more");
    let nope = &more.embeds[2];
    assert_eq!(&t[t.find("![[Nope]]").unwrap()..][..9], "![[Nope]]");
    assert_eq!(nope.start, at(&t, "![[Nope]]"));
}

#[test]
fn documents_follow_their_notes_on_disk_and_in_editors() {
    let mut shell = Shell::new(&pane_vault());
    let v = shell.pane("Картина дня").version;
    // An agent changes the embedded line.
    shell.put(&format!("/v/{DAY}"), &DAY_TEXT.replace("call Bob", "call Bob at 5"));
    shell.watch(false, &[DAY]);
    let day = shell.pane("Картина дня");
    assert!(day.version > v);
    assert!(shell.pane_text("Картина дня").contains("- [ ] call Bob at 5 ^a1b2\n"));
    // A change elsewhere in the note leaves the document as it is.
    let v = day.version;
    shell.put(&format!("/v/{DAY}"), &DAY_TEXT.replace("call Bob", "call Bob at 5").replace("morning", "evening"));
    shell.watch(false, &[DAY]);
    assert_eq!(shell.pane("Картина дня").version, v);
    // Without the watcher, the scan every ten seconds checks them.
    shell.put(&format!("/v/{PROJECT}"), &PROJECT_TEXT.replace("ship it", "ship it now"));
    shell.advance(10_000);
    assert!(shell.pane_text("Картина дня").contains("- [ ] ship it now ^c3d4\n"));

    // Typed in an editor: the document follows the editor's text as it is
    // handed over, before it is saved.
    shell.show(DAY);
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let typed = (*shell.note().text).replace("call Bob at 5", "call Alice");
    shell.type_text(&typed);
    assert!(shell.pane_text("Картина дня").contains("- [ ] call Alice ^a1b2\n"));
    shell.release();
    assert_eq!(shell.disk(DAY), typed);
    // Closed again (another note in the window): read from the file as saved.
    shell.show("Welcome.md");
    assert!(shell.pane_text("Картина дня").contains("- [ ] call Alice ^a1b2\n"));
}

// ----- editing through them -----------------------------------------------------------------

#[test]
fn ticking_an_embedded_task_writes_its_note() {
    let mut shell = Shell::new(&pane_vault());
    let before = shell.pane("Картина дня");
    shell.pane_edit("Картина дня", "call Bob", "[ ]", "[x]");
    // At once: the document shows it, the note has it, with the stamp it was read with.
    let after = shell.pane("Картина дня");
    assert!(after.version > before.version);
    assert!(shell.pane_text("Картина дня").contains("- [x] call Bob ^a1b2\n"));
    assert_eq!(shell.disk(DAY), DAY_TEXT.replace("- [ ] call Bob", "- [x] call Bob"));
    let write = shell.ops.iter().rev().find(|o| matches!(o, FsOp::Write { path, .. } if path.ends_with(DAY))).unwrap();
    assert!(matches!(write, FsOp::Write { expect: Some(_), .. }));
    assert!(shell.notices().is_empty());

    // The same through the inspector's whole text (a hand-over).
    let p = shell.pane("Картина дня");
    let text = shell.pane_text("Картина дня").replace("- [ ] ship it", "- [x] ship it");
    shell.send(Event::Pane(p.id, PaneInput::TextChanged { text: text.clone(), seen: p.version }));
    assert_eq!(shell.pane_text("Картина дня"), text);
    assert_eq!(shell.disk(PROJECT), PROJECT_TEXT.replace("- [ ] ship it", "- [x] ship it"));
}

#[test]
fn a_note_changed_meanwhile_merges_or_keeps_theirs() {
    let mut shell = Shell::new(&pane_vault());
    // Another line changed on disk, unseen yet: ours goes on top.
    shell.put(&format!("/v/{DAY}"), &DAY_TEXT.replace("morning", "evening"));
    shell.pane_edit("Картина дня", "call Bob", "[ ]", "[x]");
    assert_eq!(shell.disk(DAY), DAY_TEXT.replace("morning", "evening").replace("- [ ] call Bob", "- [x] call Bob"));
    assert!(shell.notices().is_empty());

    // The same line changed: theirs stays, a notice says so, the document shows theirs.
    let theirs = PROJECT_TEXT.replace("- [ ] ship it", "- [ ] ship it today");
    shell.put(&format!("/v/{PROJECT}"), &theirs);
    let v = shell.pane("Картина дня").version;
    shell.pane_edit("Картина дня", "ship it", "[ ]", "[x]");
    assert_eq!(shell.disk(PROJECT), theirs);
    assert_eq!(shell.notices(), ["“Project X” changed meanwhile, so that change wasn’t made"]);
    assert!(shell.pane_text("Картина дня").contains("- [ ] ship it today ^c3d4\n"));
    assert!(shell.pane("Картина дня").version > v);
}

#[test]
fn an_edit_made_on_an_older_document_still_lands() {
    let mut shell = Shell::new(&pane_vault());
    let old = shell.pane("Картина дня");
    let old_text = (*old.text.clone().unwrap()).clone();
    // The agent rewrites the pane before the inspector's edit arrives:
    // everything after its first line moves.
    shell.put(&format!("/v/{DAY_PANE}"), &DAY_PANE_TEXT.replace("stand-up", "stand-up, then the dentist"));
    shell.watch(false, &[DAY_PANE]);
    assert!(shell.pane("Картина дня").version > old.version);
    let box_at = at(&old_text, "[ ] call") + 1;
    let edit = TextEdit { start: box_at, end: box_at + 1, text: "x".into() };
    shell.send(Event::Pane(old.id, PaneInput::Edit { seen: old.version, edits: vec![edit] }));
    assert_eq!(shell.disk(DAY), DAY_TEXT.replace("- [ ] call Bob", "- [x] call Bob"));
    assert!(shell.pane_text("Картина дня").contains("stand-up, then the dentist\n\n## Today\n- [x] call Bob"));
    // Too old (or never made): the shell takes the document again.
    let v = shell.pane("Картина дня").version;
    shell.send(Event::Pane(old.id, PaneInput::Edit { seen: 999, edits: vec![] }));
    assert_eq!(shell.pane("Картина дня").version, v + 1);
}

#[test]
fn a_note_open_in_a_window_gets_the_edit_from_its_sync() {
    let mut shell = Shell::new(&pane_vault());
    shell.show(DAY);
    let before = shell.note();
    shell.pane_edit("Картина дня", "call Bob", "[ ]", "[x]");
    let note = shell.note();
    assert_eq!(note.kind, ContentKind::Edit);
    assert_eq!(note.edits_from, before.version);
    let expected = DAY_TEXT.replace("- [ ] call Bob", "- [x] call Bob");
    assert_eq!(apply_edits(DAY_TEXT, &note.edits), expected);
    assert_eq!(shell.disk(DAY), expected);
    assert!(shell.pane_text("Картина дня").contains("- [x] call Bob ^a1b2\n"));

    // The editor had typed something else meanwhile: both stay.
    shell.type_text(&expected.replace("morning", "noon"));
    shell.pane_edit("Картина дня", "call Bob", "[x]", "[ ]");
    assert_eq!(shell.disk(DAY), DAY_TEXT.replace("morning", "noon"));
}

#[test]
fn the_panes_own_text_is_edited_in_its_file() {
    let mut shell = Shell::new(&pane_vault());
    shell.pane_edit("Картина дня", "stand-up", "stand-up", "stand-up · 14:00 dentist");
    assert_eq!(shell.disk(DAY_PANE), DAY_PANE_TEXT.replace("stand-up", "stand-up · 14:00 dentist"));
    assert!(shell.pane_text("Картина дня").starts_with("**10:00** stand-up · 14:00 dentist\n"));
    // Typing right after an embed goes into the embedded note; a line
    // under it, into the pane; both in one hand-over.
    shell.show("job/Spec.md");
    let p = shell.pane("Job");
    assert_eq!(shell.pane_text("Job"), "## Tasks\n- [ ] ship it ^c3d4\n- [x] plan\n");
    let text = "## Tasks\n- [ ] ship it ^c3d4\n- [x] plan B\nNote\n";
    shell.send(Event::Pane(p.id, PaneInput::TextChanged { text: text.into(), seen: p.version }));
    assert_eq!(shell.pane_text("Job"), text);
    assert_eq!(shell.disk(PROJECT), PROJECT_TEXT.replace("plan", "plan B"));
    assert_eq!(shell.disk(JOB_PANE), "---\ntitle: Job\n---\n![[Project X#Tasks]]\nNote\n");
    // A new embed typed into the pane shows what it embeds.
    let p = shell.pane("Job");
    shell.send(Event::Pane(p.id, PaneInput::TextChanged { text: format!("{text}![[Spec]]\n"), seen: p.version }));
    assert_eq!(shell.pane_text("Job"), format!("{text}Spec body\nmore\n"));
}

#[test]
fn an_edit_across_an_embeds_edge_is_turned_down() {
    let mut shell = Shell::new(&pane_vault());
    let p = shell.pane("Картина дня");
    let text = (*p.text.clone().unwrap()).clone();
    let writes = shell.ops.iter().filter(|o| matches!(o, FsOp::Write { .. })).count();
    // From the heading into the first embed.
    let edit = TextEdit { start: at(&text, "Today"), end: at(&text, "call"), text: "X".into() };
    shell.send(Event::Pane(p.id, PaneInput::Edit { seen: p.version, edits: vec![edit] }));
    assert_eq!(shell.beeps(), 1);
    let after = shell.pane("Картина дня");
    assert!(after.version > p.version, "a new version: the shell takes the document again");
    assert_eq!(*after.text.unwrap(), text);
    assert_eq!(shell.ops.iter().filter(|o| matches!(o, FsOp::Write { .. })).count(), writes);
    // Two embeds joined (the newline between them deleted).
    let joined = text.replace("^a1b2\n- [ ] ship", "^a1b2- [ ] ship");
    shell.send(Event::Pane(p.id, PaneInput::TextChanged { text: joined, seen: after.version }));
    assert_eq!(shell.beeps(), 2);
    assert_eq!(shell.disk(DAY), DAY_TEXT);
    assert_eq!(shell.disk(DAY_PANE), DAY_PANE_TEXT);
}

// ----- pane actions ------------------------------------------------------------------------------

#[test]
fn pinning_and_moving_rewrite_the_frontmatter() {
    let mut shell = Shell::new(&pane_vault());
    shell.send_pane("run", PaneInput::Pin(true));
    assert_eq!(shell.disk(RUN_PANE), "---\npinned: true\norder: 2\n---\nAgent run\n");
    assert_eq!(shell.shown_panes(), ["Картина дня", "run"]);
    // Before the day: both numbered again; the day's other properties stay.
    let target = shell.pane("Картина дня").id;
    shell.send_pane("run", PaneInput::Move { target, after: false });
    assert_eq!(shell.disk(RUN_PANE), "---\npinned: true\norder: 1\n---\nAgent run\n");
    assert_eq!(shell.disk(DAY_PANE), DAY_PANE_TEXT.replace("order: 1", "order: 2"));
    assert_eq!(shell.shown_panes(), ["run", "Картина дня"]);
    // An unpinned pane joins the pinned where it is put.
    shell.show("job/Spec.md");
    let target = shell.pane("run").id;
    shell.send_pane("Job", PaneInput::Move { target, after: true });
    assert_eq!(shell.disk(JOB_PANE), "---\ntitle: Job\npinned: true\norder: 2\n---\n![[Project X#Tasks]]\n");
    assert_eq!(shell.shown_panes(), ["run", "Job", "Картина дня"]);
    // Put next to an unpinned one, it is unpinned.
    shell.send_pane("Картина дня", PaneInput::Pin(false));
    assert!(shell.disk(DAY_PANE).contains("pinned: false\n"));
    let target = shell.pane("Картина дня").id;
    shell.send_pane("run", PaneInput::Move { target, after: false });
    assert!(shell.disk(RUN_PANE).contains("pinned: false\n"));
    assert_eq!(shell.shown_panes(), ["Job", "run", "Картина дня"], "the unpinned: the newest first");
}

#[test]
fn closing_trashes_an_unpinned_pane() {
    let mut shell = Shell::new(&pane_vault());
    shell.send_pane("Картина дня", PaneInput::Close);
    assert_eq!(shell.beeps(), 1, "pinned panes stay");
    assert!(shell.exists(DAY_PANE));
    shell.send_pane("run", PaneInput::Close);
    assert_eq!(shell.trashed, [format!("{ROOT}/{RUN_PANE}")]);
    assert_eq!(shell.shown_panes(), ["Картина дня"]);
    // Where the Trash fails, the vault's own `.trash` takes it.
    shell.no_trash = true;
    shell.put("/v/.sunderstone/panes/tmp.md", "x\n");
    shell.watch(true, &[".sunderstone/panes/tmp.md"]);
    shell.send_pane("tmp", PaneInput::Close);
    assert!(shell.exists(".trash/tmp.md"));
    assert_eq!(shell.shown_panes(), ["Картина дня"]);
}

#[test]
fn a_pane_opens_as_a_note_and_collapses() {
    let mut shell = Shell::new(&pane_vault());
    shell.send_pane("run", PaneInput::Open { new_window: false });
    assert_eq!(shell.note_path().as_deref(), Some(RUN_PANE));
    assert_eq!(shell.window().title, "run");
    // Edited there: the pane follows the editor.
    shell.type_text("Agent run, edited\n");
    assert_eq!(shell.pane_text("run"), "Agent run, edited\n");
    assert_eq!(shell.disk(RUN_PANE), "Agent run, edited\n");
    // Edited in the pane: the editor gets it.
    shell.pane_edit("run", "edited", "edited", "done");
    assert_eq!(*shell.note().text, "Agent run, done\n");
    // Back and Forward know pane files.
    shell.send(Event::Window(shell.window().id, WindowInput::Back));
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    assert!(shell.window().can_go_forward);

    // Collapsed: kept in state.json.
    shell.send_pane("Картина дня", PaneInput::SetCollapsed(true));
    assert!(shell.pane("Картина дня").collapsed);
    shell.advance(1000);
    assert!(shell.store["state.json"].contains("collapsed_panes"), "{}", shell.store["state.json"]);
    assert!(shell.store["state.json"].contains(DAY_PANE));
    shell.send_pane("Картина дня", PaneInput::SetCollapsed(false));
    assert!(!shell.pane("Картина дня").collapsed);
}

#[test]
fn collapsed_panes_come_back_collapsed() {
    let state = format!(r#"{{"collapsed_panes": {{"/v": ["{RUN_PANE}"]}}}}"#);
    let shell = Shell::with(&pane_vault(), &[("settings.json", r#"{"vault": "/v"}"#), ("state.json", &state)]);
    assert!(shell.pane("run").collapsed);
    assert!(!shell.pane("Картина дня").collapsed);
}

#[test]
fn action_links_open_notes_and_ask_for_agents() {
    let mut shell = Shell::new(&pane_vault());
    shell.send(Event::OpenUrl("sunderstone://open?path=job%2FProject%20X.md&line=4".into()));
    let note = shell.note();
    assert_eq!(note.path, PROJECT);
    assert_eq!(note.caret, Some(at(PROJECT_TEXT, "- [ ] ship")));
    // Open already: the caret moves.
    shell.send(Event::OpenUrl("sunderstone://open?path=Project%20X&line=3".into()));
    let again = shell.note();
    assert_eq!((again.id, again.caret), (note.id, Some(at(PROJECT_TEXT, "## Tasks"))));
    // A pane file, by its absolute path.
    shell.send(Event::OpenUrl(format!("sunderstone://open?path={ROOT}/{RUN_PANE}")));
    assert_eq!(shell.note_path().as_deref(), Some(RUN_PANE));

    // An agent link asks the Claude app (see `tests/agents.rs`), every
    // click again.
    shell.send(Event::OpenUrl("sunderstone://agent?skill=day-picture&prompt=again".into()));
    shell.send(Event::OpenUrl("sunderstone://agent?skill=day-picture&prompt=again".into()));
    let opened: Vec<&PlatformOp> = shell.platform.iter().filter(|p| matches!(p, PlatformOp::OpenUrl(u) if u.starts_with("claude://code/new?"))).collect();
    assert_eq!(opened.len(), 2);
    assert!(shell.view().runs.is_empty() && shell.agent_runs.is_empty());
}

#[test]
fn the_view_keeps_its_panes_while_nothing_changes() {
    let mut shell = Shell::new(&pane_vault());
    let a = shell.view().panes.clone();
    shell.advance(1000);
    shell.send(Event::Focus(Focus::default()));
    assert!(Arc::ptr_eq(&a, &shell.view().panes));
    shell.pane_edit("Картина дня", "call Bob", "[ ]", "[x]");
    assert!(!Arc::ptr_eq(&a, &shell.view().panes));
}

#[test]
fn quitting_waits_for_a_panes_write() {
    let mut shell = Shell::new(&pane_vault());
    shell.hold = |op| matches!(op, FsOp::Write { path, .. } if path.ends_with("2026-11-23.md"));
    shell.pane_edit("Картина дня", "call Bob", "[ ]", "[x]");
    shell.send(Event::Quitting);
    assert!(!shell.platform.contains(&PlatformOp::Quit));
    shell.release();
    assert!(shell.platform.contains(&PlatformOp::Quit));
    assert!(shell.disk(DAY).contains("- [x] call Bob"));
}



#[test]
fn embeds_follow_notes_that_come_and_go() {
    let mut shell = Shell::new(&pane_vault());
    shell.put("/v/.sunderstone/panes/more.md", "---\npinned: true\n---\n![[Later]]\n![[Spec]]\n");
    shell.watch(true, &[".sunderstone/panes/more.md"]);
    assert!(shell.pane("more").embeds[0].missing);
    // The note is made: the next scan's index finds it.
    shell.put("/v/Later.md", "Now here\n");
    shell.watch(true, &["Later.md"]);
    assert_eq!(shell.pane_text("more"), "Now here\nSpec body\nmore\n");
    assert!(!shell.pane("more").embeds[0].missing);
    // It goes again.
    shell.files.remove("/v/Later.md");
    shell.watch(true, &["Later.md"]);
    assert_eq!(shell.pane_text("more"), "![[Later]]\nSpec body\nmore\n");
    assert!(shell.pane("more").embeds[0].missing);

    // A note that isn't UTF-8 is shown, not changed.
    shell.files.get_mut("/v/job/Spec.md").unwrap().lossy = true;
    shell.put("/v/job/Spec.md", "---\nstatus: draft\n---\n\nSpec body\nmore\n");
    shell.files.get_mut("/v/job/Spec.md").unwrap().lossy = true;
    shell.watch(false, &["job/Spec.md"]);
    let more = shell.pane("more");
    assert!(more.embeds[1].read_only);
    let v = more.version;
    shell.pane_edit("more", "Spec body", "body", "text");
    assert_eq!(shell.notices(), ["“Spec” isn’t UTF-8 text, so it can’t be changed"]);
    assert!(shell.pane("more").version > v);
    assert!(shell.disk("job/Spec.md").contains("Spec body"));
}

// ----- Add to Panes ----------------------------------------------------------------------------

#[test]
fn add_to_panes_puts_a_note_beside_every_note() {
    let mut shell = Shell::new(&pane_vault());
    shell.show(PROJECT);
    let asked = shell.window().pane_requests;
    shell.cmd("file.add-to-panes");
    // A pane of the vault's that is the whole note, by its name.
    assert_eq!(shell.disk(".sunderstone/panes/Project X.md"), "![[Project X]]\n");
    let pane = shell.pane("Project X");
    assert!(shell.pane_text("Project X").contains("- [ ] ship it ^c3d4"), "{:?}", shell.pane_text("Project X"));
    // Shown, chosen, in the window; beside every note.
    assert_eq!((shell.window().pane_requests, shell.window().pane_request), (asked + 1, Some(pane.id)));
    shell.show("Welcome.md");
    assert!(shell.shown_panes().contains(&"Project X".to_string()), "{:?}", shell.shown_panes());
    // Again (from the sidebar): the same pane shown again, no second file.
    shell.send(Event::Files(FileInput::AddToPanes { path: PROJECT.into() }));
    assert_eq!((shell.window().pane_requests, shell.window().pane_request), (asked + 2, Some(pane.id)));
    assert!(!shell.exists(".sunderstone/panes/Project X 1.md"));
    // Its text edits the note.
    shell.pane_edit("Project X", "free text", "free", "plain");
    assert!(shell.disk(PROJECT).contains("plain text"), "{:?}", shell.disk(PROJECT));
    // Another note of that name: by its path, in a numbered file, titled.
    shell.put("/v/other/Project X.md", "Other\n");
    shell.watch(true, &["other/Project X.md"]);
    shell.send(Event::Files(FileInput::AddToPanes { path: "other/Project X.md".into() }));
    assert_eq!(shell.disk(".sunderstone/panes/Project X 1.md"), "---\ntitle: \"Project X\"\n---\n![[other/Project X]]\n");
    let other = shell.panes().into_iter().find(|p| p.path == ".sunderstone/panes/Project X 1.md").expect("the second pane");
    assert_eq!((other.title.as_str(), shell.window().pane_request), ("Project X", Some(other.id)));
    assert_eq!(other.text.as_deref().map(String::as_str), Some("Other\n"));
    // A note renamed with its links: the pane follows it.
    shell.send(Event::Files(FileInput::Rename { path: PROJECT.into(), name: "Project Y".into() }));
    assert_eq!(shell.disk(".sunderstone/panes/Project X.md"), "![[Project Y]]\n");
    // Close Pane: the pane's file to the Trash, the note stays.
    shell.send(Event::Pane(pane.id, PaneInput::Close));
    assert!(shell.trashed.contains(&format!("{ROOT}/.sunderstone/panes/Project X.md")));
    assert!(shell.exists("job/Project Y.md"));
    // Not a note: a beep.
    let beeps = shell.beeps();
    shell.send(Event::Files(FileInput::AddToPanes { path: "img.png".into() }));
    assert_eq!(shell.beeps(), beeps + 1);
}
