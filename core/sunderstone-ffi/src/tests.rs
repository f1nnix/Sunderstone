//! The FFI layer over the real runtime and the real core, on a temporary
//! vault with an ephemeral support folder: what the snapshot and the
//! fetches say, and when the versions move.
//!
//! `Runtime::settle` cannot be used once a vault is open (the vault's poll
//! timer always counts as activity), so the tests poll snapshots.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use parking_lot::Mutex;

use crate::host::Host;
use crate::input::{
    AttachItem, EditorInput, Focus, FocusArea, Input, KeysEdit, PaneInput, SettingsEdit, SidebarInput, SwitcherInput, SwitcherKind,
    WindowInput,
};
use crate::keys::BindingLayer;
use crate::snapshot::{ContentKind, NoteEdit, NoteSnapshot, Snapshot, WindowSnapshot};
use crate::{Core, StartOptions, SupportLocation};

#[derive(Default)]
struct Recorder {
    changed: AtomicUsize,
    calls: Mutex<Vec<String>>,
}

impl Host for Recorder {
    fn changed(&self) {
        self.changed.fetch_add(1, Ordering::SeqCst);
    }
    fn open_url(&self, url: String) {
        self.calls.lock().push(format!("open_url {url}"));
    }
    fn reveal(&self, path: String) {
        self.calls.lock().push(format!("reveal {path}"));
    }
    fn write_clipboard(&self, text: String) {
        self.calls.lock().push(format!("clipboard {text}"));
    }
    fn beep(&self) {
        self.calls.lock().push("beep".into());
    }
    fn quit(&self) {
        self.calls.lock().push("quit".into());
    }
}

const WAIT: Duration = Duration::from_secs(15);

struct Fixture {
    _tmp: tempfile::TempDir,
    vault: PathBuf,
    host: Arc<Recorder>,
    core: Arc<Core>,
}

fn files() -> Vec<(&'static str, &'static str)> {
    vec![
        ("Welcome.md", "Hello\n"),
        ("Projects/Old.md", "one\ntwo\nthree\n"),
        ("Other.md", "See [[Old]].\n"),
        (".obsidian/app.json", "{}"),
    ]
}

impl Fixture {
    fn start(note: Option<&str>) -> Fixture {
        Fixture::start_with(SupportLocation::Ephemeral, note, None)
    }

    fn start_with(support: SupportLocation, note: Option<&str>, tmp: Option<tempfile::TempDir>) -> Fixture {
        let tmp = tmp.unwrap_or_else(|| tempfile::tempdir().unwrap());
        let vault = tmp.path().canonicalize().unwrap().join("Vault");
        for (rel, text) in files() {
            let path = vault.join(rel);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        }
        let host = Arc::new(Recorder::default());
        let options = StartOptions {
            support,
            vault: Some(vault.to_str().unwrap().to_string()),
            note: note.map(str::to_string),
            bridge: false,
            helper: None,
            approvals: false,
            ..StartOptions::default()
        };
        let core = Core::start(host.clone(), options);
        let f = Fixture { _tmp: tmp, vault, host, core };
        f.wait("the vault and its note", |s| s.ready && s.vault.is_some() && note_of(s).is_some());
        f
    }

    fn wait(&self, what: &str, done: impl Fn(&Snapshot) -> bool) -> Snapshot {
        let deadline = Instant::now() + WAIT;
        loop {
            let snap = self.core.snapshot();
            if done(&snap) {
                return snap;
            }
            assert!(Instant::now() < deadline, "timed out waiting for {what}: {snap:#?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn send(&self, input: Input) {
        self.core.send(input);
    }

    fn disk(&self, rel: &str) -> String {
        std::fs::read_to_string(self.vault.join(rel)).unwrap_or_default()
    }

    fn row_names(&self) -> Vec<String> {
        self.core.sidebar_rows(0, 100).into_iter().map(|r| r.name).collect()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.core.shutdown();
    }
}

fn window_of(s: &Snapshot) -> &WindowSnapshot {
    let id = s.active_window.expect("an active window");
    s.windows.iter().find(|w| w.id == id).expect("the active window is listed")
}

fn note_of(s: &Snapshot) -> Option<&NoteSnapshot> {
    s.active_window.and_then(|id| s.windows.iter().find(|w| w.id == id)).and_then(|w| w.note.as_ref())
}

fn apply(text: &str, edits: &[crate::snapshot::NoteEdit]) -> String {
    let mut units: Vec<u16> = text.encode_utf16().collect();
    // In order, against the old text: apply from the last one.
    for e in edits.iter().rev() {
        units.splice(e.start as usize..e.end as usize, e.text.encode_utf16());
    }
    String::from_utf16(&units).unwrap()
}

#[test]
fn starts_ready_with_the_vault_from_the_options() {
    let f = Fixture::start(None);
    let s = f.core.snapshot();
    assert!(s.ready);
    let vault = s.vault.as_ref().unwrap();
    assert_eq!(vault.name, "Vault");
    assert_eq!(Path::new(&vault.root), f.vault);
    assert_eq!(s.windows.len(), 1);
    // No last note: the first note, a level's notes first.
    let note = note_of(&s).unwrap();
    assert_eq!((note.path.as_str(), note.title.as_str(), note.folder.as_str()), ("Other.md", "Other", ""));
    assert_eq!(note.kind, ContentKind::Load);
    assert_eq!(window_of(&s).title, "Other");
    assert_eq!(f.core.note_text(note.id).as_deref(), Some("See [[Old]].\n"));
    assert_eq!(f.core.note_text(note.id + 1000), None);

    // The sidebar: rows by range, the tree depth first; hidden folders skipped.
    assert_eq!(s.sidebar.row_count, 3);
    assert_eq!(f.row_names(), ["Projects", "Other", "Welcome"]);
    assert_eq!(f.core.sidebar_rows(1, 1)[0].name, "Other");
    assert!(f.core.sidebar_rows(5, 10).is_empty());
    let rows = f.core.sidebar_rows(0, 3);
    assert!(rows[1].selected && rows[1].active && !rows[0].expanded && rows[0].folder);
    let tree = f.core.sidebar_tree();
    let shape: Vec<(&str, u32, u32)> = tree.iter().map(|n| (n.path.as_str(), n.depth, n.descendants)).collect();
    assert_eq!(shape, [("Projects", 0, 1), ("Projects/Old.md", 1, 0), ("Other.md", 0, 0), ("Welcome.md", 0, 0)]);

    // Commands, keys, settings.
    let commands = f.core.commands();
    let new_note = commands.iter().find(|c| c.id == "file.new-note").unwrap();
    assert_eq!((new_note.shortcut.as_deref(), new_note.enabled), (Some("⌘N"), true));
    assert_eq!(new_note.menu.as_ref().unwrap().menu, "File");
    assert!(f.core.key_table().iter().any(|b| b.command == "go.back" && b.keys == "cmd-[" && b.active));
    let settings = f.core.settings();
    assert_eq!((settings.theme.as_str(), settings.text_scale), ("system", 1.0));
    let remote = settings.remote_mcp;
    assert_eq!((remote.enabled, remote.address.as_str(), remote.port), (false, "127.0.0.1", 7337));
    assert_eq!((remote.listening, remote.token, remote.client_setup), (None, None, None));
    assert_eq!(remote.url, "http://127.0.0.1:7337/mcp");
    assert!(f.core.notices().is_empty());
    assert!(f.host.changed.load(Ordering::SeqCst) >= 1);
}

#[test]
fn the_note_from_the_options_opens() {
    let f = Fixture::start(Some("Projects/Old.md"));
    let s = f.core.snapshot();
    let note = note_of(&s).unwrap();
    assert_eq!((note.path.as_str(), note.folder.as_str()), ("Projects/Old.md", "Projects"));
    assert_eq!(f.core.note_text(note.id).as_deref(), Some("one\ntwo\nthree\n"));
}

#[test]
fn text_comes_by_version_and_typing_saves() {
    let f = Fixture::start(None);
    let s = f.core.snapshot();
    let window = window_of(&s).id;
    let first = note_of(&s).unwrap().clone();

    // Typing: the editor's text goes to the file; the core's version stays.
    f.send(Input::Editor {
        note: first.id,
        input: EditorInput::TextChanged { text: "See [[Old]].\nmore\n".into(), seen: first.version },
    });
    let saved = f.wait("the save", |s| note_of(s).is_some_and(|n| !n.unsaved) && f.disk("Other.md") == "See [[Old]].\nmore\n");
    assert_eq!(note_of(&saved).unwrap().version, first.version);

    // Another note: a new id, loaded whole.
    f.send(Input::Window { window, input: WindowInput::Open { path: "Projects/Old.md".into(), new_window: false } });
    let s = f.wait("Old.md", |s| note_of(s).is_some_and(|n| n.path == "Projects/Old.md"));
    let old = note_of(&s).unwrap().clone();
    assert_ne!(old.id, first.id);
    assert_eq!(old.kind, ContentKind::Load);
    assert_eq!(f.core.note_text(old.id).as_deref(), Some("one\ntwo\nthree\n"));
    assert!(window_of(&s).can_go_back);

    // A change on disk to a note the editor hasn't touched: a new version,
    // with the edits that turn the editor's text into it.
    std::fs::write(f.vault.join("Projects/Old.md"), "one\nTWO\nthree\nfour\n").unwrap();
    f.send(Input::Activated);
    let s = f.wait("the change on disk", |s| note_of(s).is_some_and(|n| n.version > old.version));
    let changed = note_of(&s).unwrap();
    let text = f.core.note_text(changed.id).unwrap();
    assert_eq!(text, "one\nTWO\nthree\nfour\n");
    assert_eq!(changed.kind, ContentKind::Edit);
    assert_eq!(changed.edits_from, old.version, "on top of the text the editor loaded");
    let edits = f.core.note_edits(changed.id);
    assert_eq!(edits.len() as u32, changed.edit_count);
    assert_eq!(apply("one\ntwo\nthree\n", &edits), text);
    f.send(Input::Editor { note: changed.id, input: EditorInput::Applied { version: changed.version } });

    // Back: the first note again, with what was typed.
    f.send(Input::Window { window, input: WindowInput::Back });
    let s = f.wait("back", |s| note_of(s).is_some_and(|n| n.path == "Other.md"));
    assert_eq!(f.core.note_text(note_of(&s).unwrap().id).as_deref(), Some("See [[Old]].\nmore\n"));
}

#[test]
fn versions_move_only_when_their_data_does() {
    let f = Fixture::start(None);
    let a = f.core.snapshot();
    let b = f.core.snapshot();
    assert_eq!(a, b, "nothing changed: the same snapshot");
    let versions = |s: &Snapshot| {
        (s.sidebar.tree_version, s.sidebar.rows_version, s.commands_version, s.keys_version, s.settings_version, s.notices_version)
    };

    // The keyboard moves to the editor: commands' states change, nothing else.
    f.send(Input::Focus { focus: Focus { area: FocusArea::Editor, in_table: false } });
    let s = f.wait("the focus", |s| s.commands_version != a.commands_version);
    assert_eq!(
        (s.sidebar.tree_version, s.sidebar.rows_version, s.keys_version, s.settings_version),
        (a.sidebar.tree_version, a.sidebar.rows_version, a.keys_version, a.settings_version)
    );
    let bold = f.core.commands().into_iter().find(|c| c.id == "format.bold").unwrap();
    assert!(bold.enabled);

    // A folder opens: the rows change, the tree doesn't.
    f.send(Input::Sidebar { input: SidebarInput::SetExpanded { path: "Projects".into(), expanded: true } });
    let s2 = f.wait("the folder", |s| s.sidebar.row_count == 4);
    assert_ne!(s2.sidebar.rows_version, s.sidebar.rows_version);
    assert_eq!(s2.sidebar.tree_version, s.sidebar.tree_version);
    assert_eq!(f.row_names(), ["Projects", "Old", "Other", "Welcome"]);

    assert_eq!(s2.index_version, a.index_version, "the files are the same");
    // A setting: only the settings.
    f.send(Input::Settings { edit: SettingsEdit::Theme { theme: "dark".into() } });
    let s3 = f.wait("the theme", |s| s.settings_version != s2.settings_version);
    assert_eq!(f.core.settings().theme, "dark");
    assert_eq!((s3.keys_version, s3.sidebar.rows_version), (s2.keys_version, s2.sidebar.rows_version));

    // A shortcut: the keys and the commands that show it.
    f.send(Input::Keys { edit: KeysEdit::Set { command: "file.new-note".into(), keys: Some(vec!["alt-cmd-n".into()]) } });
    let s4 = f.wait("the shortcut", |s| s.keys_version != s3.keys_version);
    assert_ne!(s4.commands_version, s3.commands_version);
    assert_eq!(s4.settings_version, s3.settings_version);
    let binding = f.core.key_table().into_iter().find(|b| b.command == "file.new-note").unwrap();
    assert_eq!((binding.keys.as_str(), binding.display.as_str(), binding.layer), ("alt-cmd-n", "⌥⌘N", BindingLayer::User));
    let new_note = f.core.commands().into_iter().find(|c| c.id == "file.new-note").unwrap();
    assert!(new_note.customized);

    // Quick Open: its rows by version; moving the selection keeps them.
    f.send(Input::Switcher { input: SwitcherInput::Open { kind: SwitcherKind::Notes } });
    f.send(Input::Switcher { input: SwitcherInput::Query { query: "o".into() } });
    let s5 = f.wait("Quick Open", |s| s.switcher.as_ref().is_some_and(|w| w.query == "o" && w.row_count >= 2));
    let switcher = s5.switcher.clone().unwrap();
    assert_eq!((switcher.kind, switcher.placeholder.as_str(), switcher.selected), (SwitcherKind::Notes, "Search Notes", Some(0)));
    let rows = f.core.switcher_rows(0, 100);
    assert_eq!(rows.len() as u32, switcher.row_count);
    assert!(rows.iter().any(|r| r.id == "Projects/Old.md"), "{rows:?}");
    f.send(Input::Switcher { input: SwitcherInput::Move { delta: 1 } });
    let s6 = f.wait("the selection", |s| s.switcher.as_ref().is_some_and(|w| w.selected == Some(1)));
    assert_eq!(s6.switcher.as_ref().unwrap().rows_version, switcher.rows_version);
    f.send(Input::Switcher { input: SwitcherInput::Close });
    let s7 = f.wait("closed", |s| s.switcher.is_none());
    assert_eq!(versions(&s7).0, versions(&a).0, "the tree never changed");
}

#[test]
fn key_lookups_follow_the_focus() {
    let f = Fixture::start(None);
    let k = |s: &str| vec![s.to_string()];
    let other = Focus { area: FocusArea::Other, in_table: false };
    let editor = Focus { area: FocusArea::Editor, in_table: false };
    // A command without a menu item: the table's.
    assert_eq!(f.core.command_for_keys(k("alt-cmd-2"), other).as_deref(), Some("window.tab-2"));
    // A menu item's own key: the menu bar's.
    assert_eq!(f.core.command_for_keys(k("cmd-n"), other), None);
    // Editor commands only in the editor.
    assert_eq!(f.core.command_for_keys(k("ctrl-cmd-space"), other), None);
    assert_eq!(f.core.command_for_keys(k("ctrl-cmd-space"), editor).as_deref(), Some("edit.emoji"));
    // Text keys stay with the text system.
    assert_eq!(f.core.command_for_keys(k("left"), editor), None);

    // A chord the user set: its first stroke waits for the second, except
    // where a one-stroke shortcut takes it (⌘K is Link in the editor).
    let before = f.core.snapshot().keys_version;
    f.send(Input::Keys { edit: KeysEdit::Set { command: "window.tab-1".into(), keys: Some(vec!["cmd-k cmd-1".into()]) } });
    f.wait("the chord", |s| s.keys_version != before);
    assert_eq!(f.core.chord_start(k("cmd-k"), other).as_deref(), Some("cmd-k"));
    assert_eq!(f.core.chord_start(k("cmd-k"), editor), None);
    assert_eq!(f.core.command_for_keys(k("cmd-k cmd-1"), other).as_deref(), Some("window.tab-1"));
}

#[test]
fn key_spelling_helpers() {
    assert_eq!(crate::keys::normalize_keys("shift-cmd-D".into()).as_deref(), Some("cmd-shift-d"));
    assert_eq!(crate::keys::normalize_keys("cmd-".into()), None);
    assert_eq!(crate::keys::display_keys("cmd-k cmd-s".into()), "⌘K ⌘S");
    assert!(crate::keys::shortcut_acceptable("f2".into(), "file.rename".into()));
    assert!(!crate::keys::shortcut_acceptable("d".into(), "file.new-note".into()));
    assert!(crate::keys::shortcut_acceptable("escape".into(), "text.cancel".into()));
    assert!(!crate::keys::shortcut_acceptable("".into(), "file.new-note".into()));
}

#[test]
fn changed_is_coalesced_until_the_next_snapshot() {
    let f = Fixture::start(None);
    f.core.snapshot();
    let before = f.host.changed.load(Ordering::SeqCst);
    // Many inputs, no snapshot: at most one `changed()`.
    for i in 0..50 {
        f.send(Input::Sidebar { input: SidebarInput::Resized { width: 200.0 + f64::from(i) } });
    }
    let deadline = Instant::now() + WAIT;
    while f.host.changed.load(Ordering::SeqCst) == before {
        assert!(Instant::now() < deadline, "no changed()");
        std::thread::sleep(Duration::from_millis(5));
    }
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(f.host.changed.load(Ordering::SeqCst), before + 1);
    // A snapshot re-arms it.
    let s = f.core.snapshot();
    assert_eq!(s.sidebar.width, 249.0);
    f.send(Input::Sidebar { input: SidebarInput::Resized { width: 300.0 } });
    while f.host.changed.load(Ordering::SeqCst) == before + 1 {
        assert!(Instant::now() < deadline, "no second changed()");
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn quitting_saves_and_asks_the_host_to_quit() {
    let tmp = tempfile::tempdir().unwrap();
    let support = tmp.path().canonicalize().unwrap().join("Support");
    let f = Fixture::start_with(SupportLocation::At { path: support.to_str().unwrap().into() }, None, Some(tmp));
    f.send(Input::Settings { edit: SettingsEdit::TextScale { scale: 1.2 } });
    f.wait("the scale", |_| f.core.settings().text_scale == 1.2);
    let s = f.core.snapshot();
    let note = note_of(&s).unwrap().clone();
    f.send(Input::Editor { note: note.id, input: EditorInput::TextChanged { text: "bye\n".into(), seen: note.version } });
    f.send(Input::Quitting);
    let deadline = Instant::now() + WAIT;
    while !f.host.calls.lock().iter().any(|c| c == "quit") {
        assert!(Instant::now() < deadline, "no quit: {:?}", f.host.calls.lock());
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(f.core.snapshot().quitting);
    f.core.shutdown();
    assert_eq!(f.disk("Other.md"), "bye\n");
    let settings = std::fs::read_to_string(support.join("settings.json")).unwrap();
    assert!(settings.contains("\"text_scale\": 1.2"), "{settings}");
}

#[test]
fn links_resolve_against_the_cores_index() {
    let f = Fixture::start(None);
    // Before the vault's files are scanned again, an attachment is unknown.
    assert_eq!(f.core.resolve_file("img.png".into()), None);
    std::fs::write(f.vault.join("Projects/img.png"), "PNG").unwrap();
    std::fs::create_dir_all(f.vault.join("Other")).unwrap();
    std::fs::write(f.vault.join("Other/Old.md"), "x").unwrap();
    let before = f.core.snapshot();
    f.send(Input::Activated);
    f.wait("the rescan", |_| f.core.resolve_file("img.png".into()).is_some());
    let after = f.core.snapshot();
    assert_ne!(after.index_version, before.index_version);
    assert_eq!(f.core.snapshot().index_version, after.index_version, "unchanged: the same");
    let abs = |rel: &str| f.vault.join(rel).to_str().unwrap().to_string();

    assert!(f.core.note_exists("old".into()) && f.core.note_exists("Welcome.md".into()));
    assert!(f.core.note_exists("projects/OLD".into()) && !f.core.note_exists("Projects".into()));
    assert!(!f.core.note_exists("Missing".into()) && !f.core.note_exists("".into()));
    // Two notes named Old: the shorter path (then the first) for the name.
    assert_eq!(f.core.resolve_note("Old".into()), Some(abs("Other/Old.md")));
    assert_eq!(f.core.resolve_note("Projects/Old".into()), Some(abs("Projects/Old.md")));
    assert_eq!(f.core.resolve_file("IMG.png".into()), Some(abs("Projects/img.png")));
    assert_eq!(f.core.resolve_file("Projects/img%20x.png".into()), None);
    assert_eq!(f.core.link_name(abs("Projects/Old.md")).as_deref(), Some("Projects/Old"));
    assert_eq!(f.core.link_name("Welcome.md".into()).as_deref(), Some("Welcome"));
    assert_eq!(f.core.link_name("Projects/img.png".into()).as_deref(), Some("img.png"));
    assert_eq!(f.core.link_name("nope.md".into()), None);

    let found = f.core.complete_links("old".into(), 8);
    let rows: Vec<(&str, &str, Option<&str>)> = found.iter().map(|c| (c.name.as_str(), c.path.as_str(), c.detail.as_deref())).collect();
    assert_eq!(rows, [("Other/Old", "Other/Old.md", Some("Other")), ("Projects/Old", "Projects/Old.md", Some("Projects"))]);
    assert_eq!(f.core.complete_links("".into(), 2).len(), 2);
}

#[test]
fn link_lookups_are_cheap() {
    let f = Fixture::start(None);
    for i in 0..2000 {
        let dir = f.vault.join(format!("Folder {}", i % 20));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(format!("Note {i}.md")), "").unwrap();
    }
    f.send(Input::Activated);
    // All of them: the watcher brings them in batches, in no fixed order.
    f.wait("the rescan", |_| (0..2000).rev().all(|i| f.core.note_exists(format!("note {i}"))));
    let targets: Vec<String> =
        (0..1000).map(|i| if i % 3 == 0 { format!("Missing {i}") } else { format!("Note {}", i * 2) }).collect();
    let mut best = Duration::MAX;
    for _ in 0..5 {
        // The FFI hands over a fresh String per call: so does this.
        let calls: Vec<String> = targets.clone();
        let start = Instant::now();
        let mut found = 0;
        for t in calls {
            found += usize::from(f.core.note_exists(t));
        }
        best = best.min(start.elapsed());
        assert_eq!(found, 666);
    }
    eprintln!("1000 note_exists: {best:?}");
    assert!(best < Duration::from_millis(1), "1000 lookups took {best:?}");
}

#[test]
fn pasted_and_dropped_files_come_back_as_links() {
    let f = Fixture::start(Some("Projects/Old.md"));
    let note = note_of(&f.core.snapshot()).unwrap().clone();
    let outside = f._tmp.path().canonicalize().unwrap().join("photo.jpg");
    std::fs::write(&outside, "JPEG").unwrap();
    let inside = f.vault.join("Welcome.md");
    f.send(Input::Editor {
        note: note.id,
        input: EditorInput::Attach {
            request: 41,
            items: vec![
                AttachItem::Image { bytes: vec![0x89, b'P', b'N', b'G'], ext: "png".into() },
                AttachItem::File { path: outside.to_str().unwrap().into() },
                AttachItem::File { path: inside.to_str().unwrap().into() },
            ],
        },
    });
    let s = f.wait("the links", |s| note_of(s).is_some_and(|n| n.attached.iter().any(|a| a.request == 41)));
    let text = note_of(&s).unwrap().attached.iter().find(|a| a.request == 41).unwrap().text.clone();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 3, "{text}");
    assert!(lines[0].starts_with("![[Pasted image ") && lines[0].ends_with(".png]]"), "{text}");
    assert_eq!(lines[1..], ["![[photo.jpg]]", "[[Welcome]]"]);
    // Next to the note (the default), the image's bytes as given.
    let image = &lines[0][3..lines[0].len() - 2];
    assert_eq!(std::fs::read(f.vault.join("Projects").join(image)).unwrap(), [0x89, b'P', b'N', b'G']);
    assert_eq!(f.disk("Projects/photo.jpg"), "JPEG");
    assert!(f.core.resolve_file("photo.jpg".into()).is_some(), "the index knows it at once");
}

#[test]
fn the_window_order_follows_the_tabs() {
    let f = Fixture::start(None);
    let s = f.core.snapshot();
    let first = window_of(&s).id;
    f.send(Input::Window { window: first, input: WindowInput::Open { path: "Welcome.md".into(), new_window: true } });
    let s = f.wait("two windows", |s| s.windows.len() == 2 && s.windows.iter().all(|w| w.note.is_some()));
    let second = s.windows[1].id;
    f.send(Input::WindowsArranged { groups: vec![vec![second], vec![first]] });
    let s = f.wait("the new order", |s| s.windows.first().map(|w| w.id) == Some(second));
    assert_eq!(s.windows.iter().map(|w| w.id).collect::<Vec<_>>(), [second, first]);
}

#[test]
fn panes_come_by_version_and_edit_the_notes_they_show() {
    let f = Fixture::start(None);
    std::fs::create_dir_all(f.vault.join(".sunderstone/panes")).unwrap();
    std::fs::create_dir_all(f.vault.join("Projects/.sunderstone/panes")).unwrap();
    std::fs::write(f.vault.join("Projects/Old.md"), "one\n- [ ] two ^t1\nthree\n").unwrap();
    std::fs::write(f.vault.join(".sunderstone/panes/Today.md"), "---\ntitle: Today\npinned: true\nicon: sun.max\n---\n## Tasks\n![[Old#^t1]]\n").unwrap();
    std::fs::write(f.vault.join("Projects/.sunderstone/panes/run.md"), "Run\n").unwrap();
    f.send(Input::Activated);
    let s = f.wait("the panes", |s| s.pane_count == 2 && f.core.panes().first().is_some_and(|p| p.ready));
    let panes = f.core.panes();
    let titles: Vec<&str> = panes.iter().map(|p| p.title.as_str()).collect();
    assert_eq!(titles, ["Today", "run"]);
    let today = panes[0].clone();
    assert_eq!((today.icon.as_deref(), today.pinned, today.scope.as_str()), (Some("sun.max"), true, ""));
    assert_eq!((panes[1].scope.as_str(), panes[1].pinned, panes[1].ready), ("Projects", false, false));
    assert_eq!(Path::new(&today.abs_path), f.vault.join(".sunderstone/panes/Today.md"));
    // The window of a note at the top shows the vault's pane only.
    assert_eq!(window_of(&s).panes, [today.id]);
    let doc = f.core.pane_document(today.id).unwrap();
    assert_eq!((doc.text.as_str(), doc.version), ("## Tasks\n- [ ] two ^t1\n", today.version));
    let e = &doc.embeds[..];
    assert_eq!(e.len(), 1);
    assert_eq!((e[0].start, e[0].end, e[0].link.as_str()), (9, 22, "Old#^t1"));
    assert_eq!((e[0].source_path.as_deref(), e[0].source_title.as_str(), e[0].missing), (Some("Projects/Old.md"), "Old", false));
    assert_eq!(e[0].source_line, Some(2));
    assert_eq!(f.core.pane_document(today.id + 1000), None);
    assert_eq!(f.core.snapshot().panes_version, s.panes_version, "nothing changed: the same version");

    // A ticked box: into the note, at once.
    let edit = NoteEdit { start: 12, end: 13, text: "x".into() };
    f.send(Input::Pane { pane: today.id, input: PaneInput::Edit { seen: doc.version, edits: vec![edit] } });
    let s2 = f.wait("the tick", |x| x.panes_version != s.panes_version && f.disk("Projects/Old.md") == "one\n- [x] two ^t1\nthree\n");
    let ticked = f.core.panes()[0].clone();
    assert!(ticked.version > today.version);
    assert_eq!(f.core.pane_document(today.id).unwrap().text, "## Tasks\n- [x] two ^t1\n");

    // Collapsed and pinned state: the list's version moves.
    f.send(Input::Pane { pane: today.id, input: PaneInput::SetCollapsed { collapsed: true } });
    let s3 = f.wait("collapsed", |s| s.panes_version != s2.panes_version);
    assert!(f.core.panes()[0].collapsed);
    f.send(Input::Pane { pane: panes[1].id, input: PaneInput::Pin { pinned: true } });
    // The view says pinned at once; the frontmatter lands on disk a moment later.
    let pinned = "---\npinned: true\norder: 1\n---\nRun\n";
    f.wait("pinned", |s| {
        s.panes_version != s3.panes_version
            && f.core.panes().iter().all(|p| p.pinned)
            && f.disk("Projects/.sunderstone/panes/run.md") == pinned
    });

    // A note of the folder: its pane shows too.
    let window = window_of(&s2).id;
    f.send(Input::Window { window, input: WindowInput::Open { path: "Projects/Old.md".into(), new_window: false } });
    let s4 = f.wait("the folder's pane", |s| window_of(s).panes.len() == 2);
    // `run` has an order now, `Today` none: `run` first.
    assert_eq!(window_of(&s4).panes, [panes[1].id, today.id]);
    assert_eq!(s4.agent_request, None, "superseded by runs");
}

/// A fake agent (never the real `claude`): `agent_command` names a script
/// in the test's folder that writes Claude Code's stream-json.
fn fake_agent(f: &Fixture, name: &str, body: &str) -> String {
    use std::os::unix::fs::PermissionsExt;
    let path = f._tmp.path().join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let program = path.to_str().unwrap().to_string();
    f.send(Input::Settings { edit: SettingsEdit::AgentCommand { command: Some(vec![program.clone(), "{prompt}".into(), "{cwd}".into()]) } });
    f.wait("the agent command", |_| f.core.settings().agent_command.first() == Some(&program));
    program
}

#[test]
fn ask_agent_opens_the_claude_app_and_runs_end_in_a_notification() {
    let f = Fixture::start(Some("Projects/Old.md"));
    let notes = Arc::new(Notes::default());
    f.core.set_notifier(notes.clone());
    // Skills and rules of the note's folder chain.
    std::fs::create_dir_all(f.vault.join("Projects/.claude/skills/tidy")).unwrap();
    std::fs::write(f.vault.join("Projects/.claude/skills/tidy/SKILL.md"), "---\nname: tidy\ndescription: Tidies the project.\n---\n").unwrap();
    std::fs::write(f.vault.join("AGENTS.md"), "Rules.\n").unwrap();
    let before = f.core.snapshot();
    f.send(Input::Activated);
    let s = f.wait("the skill", |s| window_of(s).agent_version != window_of(&before).agent_version
        && f.core.agent_context(window_of(s).id).is_some_and(|c| !c.skills.is_empty() && !c.folders[0].rules.is_empty()));
    let context = f.core.agent_context(window_of(&s).id).unwrap();
    assert_eq!(context.folder, "Projects");
    assert_eq!(context.folders.iter().map(|x| (x.path.as_str(), x.rules.clone())).collect::<Vec<_>>(), [("", vec!["AGENTS.md".to_string()]), ("Projects", vec![])]);
    assert_eq!((context.skills[0].name.as_str(), context.skills[0].description.as_str()), ("tidy", "Tidies the project."));
    assert_eq!(f.core.agent_context(999_999), None);

    // Ask Agent… opens the Claude app in the note's folder, the note in
    // its composer: no run, no pane.
    let folder = sunderstone_app::paths::percent_encode(&f.vault.join("Projects").display().to_string());
    f.send(Input::Command { id: "agent.ask".into() });
    let want = format!("open_url claude://code/new?folder={folder}&q=%40Old.md%20");
    f.wait("the Claude app", |_| f.host.calls.lock().contains(&want));
    // A folder's Run Skill ▸: the skill, in that folder.
    f.send(Input::Agent { input: crate::input::AgentInput::Ask { folder: Some("Projects".into()), skill: Some("tidy".into()) } });
    f.wait("the skill in the Claude app", |_| f.host.calls.lock().iter().any(|c| c.starts_with("open_url claude://") && c.contains("tidy")));
    let s = f.core.snapshot();
    assert_eq!((s.run_count, f.core.panes().len()), (0, 0));

    // A run in the background that finishes: a notification, its click
    // opening the session in the Claude app.
    let note = f.vault.join("Projects/Old.md");
    let body = format!(
        r#"echo '{{"type":"system","subtype":"init","session_id":"fake-ffi"}}'
echo '{{"type":"assistant","message":{{"content":[{{"type":"tool_use","id":"t1","name":"Edit","input":{{"file_path":"{note}"}}}}]}}}}'
printf 'one\ntwo\nthree\nfour\n' > '{note}'
echo '{{"type":"user","message":{{"content":[{{"type":"tool_result","tool_use_id":"t1"}}]}}}}'
echo '{{"type":"result","subtype":"success","is_error":false,"result":"Added four.","duration_ms":10,"total_cost_usd":0.001}}'
"#,
        note = note.display()
    );
    fake_agent(&f, "fake-claude", &body);
    let s0 = f.core.snapshot();
    f.send(Input::Agent { input: crate::input::AgentInput::Start { folder: None, skill: None, prompt: Some("Add four".into()), note: None, request: None } });
    let s1 = f.wait("the run's end", |s| {
        s.run_count == 1 && s.running_runs == 0 && f.core.agent_runs().first().is_some_and(|r| r.exit_code.is_some())
    });
    assert!(s1.runs_version != s0.runs_version);
    let run = f.core.agent_runs().remove(0);
    assert_eq!(run.state, crate::snapshot::AgentRunState::Done { ok: true });
    assert_eq!((run.title.as_str(), run.folder.as_str(), run.session.as_deref()), ("Run: Add four", "Projects", Some("fake-ffi")));
    assert_eq!(run.changed, ["Projects/Old.md"]);
    assert_eq!(run.result.as_deref(), Some("Added four."));
    assert!(f.core.panes().is_empty(), "no pane");
    f.wait("the notification", |_| !notes.posted.lock().is_empty());
    assert_eq!(
        notes.posted.lock()[0],
        (Some("Add four".into()), "Added four.".into(), Some("claude://resume?session=fake-ffi".into()))
    );
    // The open note took the agent's change.
    f.wait("the note", |s| note_of(s).is_some_and(|n| f.core.note_text(n.id).as_deref() == Some("one\ntwo\nthree\nfour\n")));

    // A run that is cancelled: no notification.
    fake_agent(&f, "slow-claude", "echo '{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"slow\"}'\nsleep 30\n");
    f.send(Input::Agent { input: crate::input::AgentInput::Start { folder: None, skill: Some("tidy".into()), prompt: None, note: None, request: None } });
    f.wait("running", |s| s.running_runs == 1 && f.core.agent_runs().first().is_some_and(|r| r.session.is_some()));
    let run = f.core.agent_runs().remove(0);
    assert_eq!((run.skill.as_deref(), run.title.as_str()), (Some("tidy"), "Run: tidy"));
    let asked = Instant::now();
    f.send(Input::Agent { input: crate::input::AgentInput::Cancel { run: run.id } });
    f.wait("cancelled", |s| s.running_runs == 0);
    assert!(asked.elapsed() < Duration::from_secs(5));
    assert_eq!(f.core.agent_runs()[0].state, crate::snapshot::AgentRunState::Cancelled);
    assert_eq!(notes.posted.lock().len(), 1);
}

// ----- the agents' bridge ---------------------------------------------------------------------

/// A notification as posted: (bold line, text, the link a click opens).
type Posted = (Option<String>, String, Option<String>);

#[derive(Default)]
struct Notes {
    posted: Mutex<Vec<Posted>>,
}

impl crate::host::Notifier for Notes {
    fn notify(&self, title: Option<String>, body: String, open: Option<String>) {
        self.posted.lock().push((title, body, open));
    }
}

/// One request on the socket at `socket`, and its answer.
fn call(socket: &Path, method: &str, params: serde_json::Value) -> serde_json::Value {
    use std::io::{BufRead, BufReader, Write};
    let mut stream = std::os::unix::net::UnixStream::connect(socket).expect("the bridge listens");
    let line = serde_json::json!({ "id": 1, "method": method, "params": params }).to_string();
    stream.write_all(format!("{line}\n").as_bytes()).unwrap();
    let mut answer = String::new();
    BufReader::new(stream).read_line(&mut answer).unwrap();
    serde_json::from_str(&answer).unwrap()
}

#[test]
fn agents_reach_the_core_through_the_bridge() {
    let tmp = tempfile::tempdir().unwrap();
    let support = tmp.path().canonicalize().unwrap().join("s");
    let socket = support.join("sunderstone.sock");
    let mut f = Fixture::start_with(SupportLocation::At { path: support.to_str().unwrap().into() }, Some("Projects/Old.md"), Some(tmp));
    // The fixture starts without the bridge: this core has it.
    f.core.shutdown();
    let options = StartOptions {
        support: SupportLocation::At { path: support.to_str().unwrap().into() },
        vault: Some(f.vault.to_str().unwrap().to_string()),
        note: Some("Projects/Old.md".into()),
        bridge: true,
        helper: Some("/usr/bin/true".into()),
        approvals: true,
        ..StartOptions::default()
    };
    f.core = Core::start(f.host.clone(), options);
    let notes = Arc::new(Notes::default());
    f.core.set_notifier(notes.clone());
    let s = f.wait("the note", |s| note_of(s).is_some_and(|n| n.path == "Projects/Old.md"));
    assert!(socket.exists());
    assert_eq!(std::fs::metadata(&socket).map(|m| std::os::unix::fs::PermissionsExt::mode(&m.permissions()) & 0o777).unwrap(), 0o600);

    // The editor says its selection; an agent asks what the user sees.
    let note = note_of(&s).unwrap().id;
    f.send(Input::Editor { note, input: EditorInput::Select { anchor: 4, head: 7 } });
    let state = loop {
        let state = call(&socket, "app.state", serde_json::json!({}));
        if !state["result"]["selection"].is_null() {
            break state;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(state["result"]["note"]["path"], "Projects/Old.md");
    assert_eq!(state["result"]["selection"]["text"], "two");

    // A notification goes to the notifier.
    let answer = call(&socket, "app.notify", serde_json::json!({ "text": "Done", "title": "Weekly" }));
    assert_eq!(answer["result"]["notified"], true);
    f.wait("the notification", |_| !notes.posted.lock().is_empty());
    assert_eq!(notes.posted.lock()[0], (Some("Weekly".into()), "Done".into(), None));

    // An approval shows in the snapshot until the user answers.
    let asking = std::thread::spawn({
        let socket = socket.clone();
        move || call(&socket, "agent.approve", serde_json::json!({ "tool_name": "Bash", "input": { "command": "make" } }))
    });
    let s = f.wait("the question", |s| s.approval.is_some());
    // The question's connection is open: an Sunderstone in the background stays.
    let busy = f.core.bridge_activity();
    assert!(busy.connections >= 1 && busy.requests >= 3, "{busy:?}");
    let a = s.approval.clone().unwrap();
    assert_eq!((a.tool.as_str(), a.summary.as_str(), a.details.as_str(), s.approval_count), ("Bash", "Bash: make", "make", 1));
    f.send(Input::Approve { id: a.id, allow: true });
    let answer = asking.join().unwrap();
    assert_eq!(answer["result"], serde_json::json!({ "behavior": "allow", "updatedInput": { "command": "make" } }));
    f.wait("no question", |s| s.approval.is_none() && s.approval_count == 0);
    let deadline = Instant::now() + WAIT;
    while f.core.bridge_activity().connections > 0 {
        assert!(Instant::now() < deadline, "the connections close");
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(f.core.bridge_activity().requests, busy.requests);

    // Shutdown removes the socket.
    f.core.shutdown();
    assert!(!socket.exists());
}

// ----- captures (the Shortcuts actions) ---------------------------------------------------------

/// Polls `Core::capture_result` (the live state: no snapshots) as a
/// background intent does.
fn capture_answer(core: &Core, request: u64) -> crate::snapshot::CaptureResult {
    let deadline = Instant::now() + WAIT;
    loop {
        if let Some(r) = core.capture_result(request) {
            return r;
        }
        assert!(Instant::now() < deadline, "no answer to capture {request}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn captures_answer_by_request_without_a_window() {
    use crate::input::CaptureAction;
    let f = Fixture::start(None);
    let s0 = f.core.snapshot();
    let photo = f.vault.parent().unwrap().join("photo.jpg");
    std::fs::write(&photo, "JPG").unwrap();
    assert_eq!(f.core.capture_result(1), None);
    f.send(Input::Capture {
        request: 1,
        action: CaptureAction::NewBlock {
            text: Some("Hello\r\n".into()),
            files: vec![photo.to_str().unwrap().into()],
            title: Some("From: Shortcuts".into()),
            open: false,
        },
    });
    let r = capture_answer(&f.core, 1);
    assert!(r.ok, "{r:?}");
    // One note a day, `daily/YYYY-MM-DD.md`; the file next to it.
    let path = r.path.clone().unwrap();
    let name = Path::new(&path).file_stem().unwrap().to_str().unwrap().to_string();
    assert_eq!(path, format!("daily/{name}.md"));
    assert!(name.len() == 10 && name.chars().filter(|c| *c == '-').count() == 2, "{path}");
    assert_eq!((r.link.clone(), r.paths.clone()), (Some(format!("[[{name}]]")), vec!["daily/photo.jpg".to_string()]));
    assert_eq!(f.disk(&path), "From: Shortcuts\nHello\n![[photo.jpg]]\n");
    assert_eq!(f.disk("daily/photo.jpg"), "JPG");
    let s1 = f.core.snapshot();
    assert_ne!(s1.capture_version, s0.capture_version);
    assert_eq!(note_of(&s1).map(|n| n.path.as_str()), Some("Other.md"), "nothing opened");

    // Open Daily Note answers once the note shows; then Add to Today
    // reaches its editor as an edit.
    f.send(Input::Capture { request: 2, action: CaptureAction::OpenDailyNote { day: None } });
    let r = capture_answer(&f.core, 2);
    let note_path = r.path.clone().unwrap();
    assert_eq!(note_path, path, "the same note");
    let s = f.wait("today's note", |s| note_of(s).is_some_and(|n| n.path == note_path));
    let before = note_of(&s).unwrap().clone();
    f.send(Input::Capture {
        request: 3,
        action: CaptureAction::AddToToday { text: Some("captured".into()), files: vec![], day: None },
    });
    let r = capture_answer(&f.core, 3);
    assert!(r.ok, "{r:?}");
    let s = f.wait("the edit", |s| note_of(s).is_some_and(|n| n.version > before.version));
    let n = note_of(&s).unwrap();
    assert_eq!(n.kind, ContentKind::Edit);
    let old = f.core.note_text(n.id).unwrap();
    assert!(old.ends_with("\n\ncaptured\n"), "{old:?}");
    assert_eq!(f.disk(&note_path), old, "saved before the answer");

    // A failure answers too.
    f.send(Input::Capture { request: 4, action: CaptureAction::AddToToday { text: None, files: vec!["/nonexistent/x.pdf".into()], day: None } });
    let r = capture_answer(&f.core, 4);
    assert_eq!((r.ok, r.message.as_deref()), (false, Some("Couldn’t copy “x.pdf”: no such file")));
}

#[test]
fn daily_notes_settings_are_the_vaults_and_an_edit_writes_them_there() {
    let f = Fixture::start(None);
    let file = ".sunderstone/plugins/daily-notes/settings.json";
    // None in the vault: the defaults, not written.
    let s = f.core.settings();
    assert_eq!(
        (s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()),
        ("daily", "YYYY-MM-DD", "templates/Daily Note Template.md")
    );
    assert!(!f.vault.join(file).exists());
    // Settings ▸ Daily Notes: the settings change, and the vault's file.
    let s0 = f.core.snapshot();
    f.send(Input::Settings { edit: SettingsEdit::DailyFolder { folder: " /journal/ ".into() } });
    let s1 = f.wait("the folder", |s| s.settings_version != s0.settings_version);
    assert_eq!(f.core.settings().daily_folder, "journal");
    assert_eq!((s1.keys_version, s1.sidebar.rows_version), (s0.keys_version, s0.sidebar.rows_version));
    f.wait("the vault's file", |_| f.disk(file).contains(r#""folder": "journal""#));
    assert!(f.disk(file).contains(r#""format": "YYYY-MM-DD""#), "{}", f.disk(file));
    f.send(Input::Settings { edit: SettingsEdit::DailyFormat { format: "YYYY/MM/YYYY-MM-DD".into() } });
    f.wait("the pattern", |_| f.core.settings().daily_format == "YYYY/MM/YYYY-MM-DD");
    f.wait("the vault's file again", |_| f.disk(file).contains(r#""format": "YYYY/MM/YYYY-MM-DD""#));
}

#[test]
fn a_capture_without_a_vault_says_so() {
    use crate::input::CaptureAction;
    let host = Arc::new(Recorder::default());
    let options = StartOptions { support: SupportLocation::Ephemeral, vault: None, note: None, bridge: false, helper: None, approvals: false, ..StartOptions::default() };
    let core = Core::start(host, options);
    core.send(Input::Capture { request: 9, action: CaptureAction::OpenDailyNote { day: None } });
    let r = capture_answer(&core, 9);
    assert_eq!((r.ok, r.message.as_deref(), r.path), (false, Some("Open a vault in Sunderstone first."), None));
    core.shutdown();
}

#[test]
fn a_shortcut_finds_its_agent_run_by_request() {
    let f = Fixture::start(None);
    fake_agent(&f, "fake-claude", "echo '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"All done.\"}'\n");
    assert!(f.core.agent_run(77).is_none());
    let start = |request, folder: Option<&str>| crate::input::AgentInput::Start {
        folder: folder.map(str::to_string),
        skill: None,
        prompt: Some("Do it".into()),
        note: None,
        request,
    };
    f.send(Input::Agent { input: start(Some(77), None) });
    let deadline = Instant::now() + WAIT;
    let run = loop {
        if let Some(r) = f.core.agent_run(77).filter(|r| r.exit_code.is_some()) {
            break r;
        }
        assert!(Instant::now() < deadline, "the run didn't end");
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!((run.request, run.state, run.result.as_deref()), (Some(77), crate::snapshot::AgentRunState::Done { ok: true }, Some("All done.")));
    // One that can't start answers as a failed run.
    f.send(Input::Agent { input: start(Some(78), Some("nowhere")) });
    let deadline = Instant::now() + WAIT;
    let run = loop {
        if let Some(r) = f.core.agent_run(78) {
            break r;
        }
        assert!(Instant::now() < deadline, "no run");
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(run.state, crate::snapshot::AgentRunState::Failed { message: "There’s no folder “nowhere” in the vault".into() });
}

// ----- a shell's own file system and watcher (iOS) ---------------------------------------------

/// The shell's file system: every operation through `run_locally`, logged,
/// but the trash, which goes to the vault's `.trash` as iOS's does.
#[derive(Default)]
struct ShellFiles {
    log: Mutex<Vec<(crate::files::FileOperationKind, Vec<crate::files::FileAccess>)>>,
    root: Mutex<Option<PathBuf>>,
}

impl crate::files::FileSystem for ShellFiles {
    fn execute(&self, op: Arc<crate::files::FileOperation>) -> Arc<crate::files::FileResult> {
        use crate::files::{FileOperationKind, FileResult};
        self.log.lock().push((op.kind(), op.accesses()));
        if op.kind() == FileOperationKind::Trash {
            let from = PathBuf::from(op.path());
            if !from.exists() {
                return FileResult::not_found();
            }
            let trash = self.root.lock().clone().unwrap().join(".trash");
            std::fs::create_dir_all(&trash).unwrap();
            return match std::fs::rename(&from, trash.join(from.file_name().unwrap())) {
                Ok(()) => FileResult::trashed(),
                Err(e) => FileResult::failed(e.to_string()),
            };
        }
        op.run_locally()
    }
}

/// The shell's watcher: holds the sinks, the test reports through them.
#[derive(Default)]
struct ShellWatcher {
    sinks: Mutex<Vec<Arc<crate::files::WatchSink>>>,
    stopped: Mutex<Vec<u64>>,
}

impl crate::files::FolderWatcher for ShellWatcher {
    fn start(&self, _root: String, sink: Arc<crate::files::WatchSink>) -> bool {
        self.sinks.lock().push(sink);
        true
    }
    fn stop(&self, sink: Arc<crate::files::WatchSink>) {
        self.stopped.lock().push(sink.id());
    }
}

#[test]
fn a_shell_brings_its_own_files_and_watcher_and_opens_the_vault_itself() {
    use crate::files::{FileIntent, FileOperationKind};
    let tmp = tempfile::tempdir().unwrap();
    let vault = tmp.path().canonicalize().unwrap().join("Vault");
    for (rel, text) in files() {
        let path = vault.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }
    let support = tmp.path().join("support");
    std::fs::create_dir_all(&support).unwrap();
    // The settings name the vault, which this shell opens itself.
    std::fs::write(support.join("settings.json"), format!(r#"{{"vault": "{}"}}"#, vault.display())).unwrap();
    let shell_files = Arc::new(ShellFiles::default());
    *shell_files.root.lock() = Some(vault.clone());
    let watcher = Arc::new(ShellWatcher::default());
    let options = StartOptions {
        support: SupportLocation::At { path: support.to_str().unwrap().into() },
        bridge: false,
        file_system: Some(shell_files.clone()),
        watcher: Some(watcher.clone()),
        agents: false,
        missing_commands: vec!["file.new-tab".into(), "window.".into()],
        restore_vault: false,
        ..StartOptions::default()
    };
    let host = Arc::new(Recorder::default());
    let core = Core::start(host.clone(), options);
    let f = Fixture { _tmp: tmp, vault: vault.clone(), host, core };
    f.wait("ready", |s| s.ready);
    std::thread::sleep(Duration::from_millis(100));
    assert!(f.core.snapshot().vault.is_none(), "the settings' vault isn't opened");
    let new_tab = f.core.commands().into_iter().find(|c| c.id == "file.new-tab").unwrap();
    assert!(!new_tab.enabled);

    f.send(Input::OpenVault { path: vault.to_str().unwrap().into(), note: Some("Welcome.md".into()) });
    let s = f.wait("the vault", |s| note_of(s).is_some_and(|n| n.path == "Welcome.md"));
    let log = shell_files.log.lock().clone();
    let root = vault.to_str().unwrap().to_string();
    assert!(log.contains(&(FileOperationKind::Scan, vec![crate::files::FileAccess { path: root.clone(), intent: FileIntent::Metadata }])), "{log:?}");
    let welcome = vault.join("Welcome.md").to_str().unwrap().to_string();
    assert!(log.contains(&(FileOperationKind::Read, vec![crate::files::FileAccess { path: welcome.clone(), intent: FileIntent::Read }])));
    assert_eq!(watcher.sinks.lock().len(), 1);
    assert_eq!(watcher.sinks.lock()[0].root(), root);

    // Typing saves through the shell's file system.
    let note = note_of(&s).unwrap();
    f.send(Input::Editor { note: note.id, input: EditorInput::TextChanged { text: "Hello there\n".into(), seen: note.version } });
    f.wait("the save", |_| f.disk("Welcome.md") == "Hello there\n");
    assert!(shell_files.log.lock().iter().any(|(k, a)| *k == FileOperationKind::Write && a[0].path == welcome && a[0].intent == FileIntent::Write));

    // Another device's change, as the shell's presenter hears it.
    std::fs::write(vault.join("Welcome.md"), "From the Mac\n").unwrap();
    let sink = watcher.sinks.lock()[0].clone();
    sink.changed(false, vec![welcome.clone(), vault.join(".obsidian/app.json").to_str().unwrap().into()]);
    let s = f.wait("the change", |s| note_of(s).is_some_and(|n| n.version > note.version));
    let n = note_of(&s).unwrap();
    assert_eq!(f.core.note_text(n.id).as_deref(), Some("From the Mac\n"));
    // A new note there, heard as a structural change.
    std::fs::write(vault.join("Projects/New.md"), "new\n").unwrap();
    sink.changed(true, vec![vault.join("Projects/New.md").to_str().unwrap().into()]);
    f.wait("the new note in the tree", |_| f.core.sidebar_tree().iter().any(|t| t.path == "Projects/New.md"));

    // The trash is the shell's.
    f.send(Input::Files { input: crate::input::FileInput::Trash { path: "Other.md".into() } });
    f.wait("the trash", |_| vault.join(".trash/Other.md").exists());
    assert!(!vault.join("Other.md").exists());

    // Agents don't run here: a link says so.
    f.send(Input::OpenUrl { url: "sunderstone://agent?prompt=hi".into() });
    f.wait("the notice", |_| f.core.notices().iter().any(|n| n.text == "Agents run in Sunderstone on the Mac"));
    assert!(f.core.agent_runs().is_empty());

    // Another vault: the old watch stops.
    let other = vault.join("Projects");
    f.send(Input::OpenVault { path: other.to_str().unwrap().into(), note: None });
    f.wait("the other vault", |s| s.vault.as_ref().is_some_and(|v| v.name == "Projects"));
    let first = watcher.sinks.lock()[0].id();
    let deadline = Instant::now() + WAIT;
    while !watcher.stopped.lock().contains(&first) {
        assert!(Instant::now() < deadline, "the first watch didn't stop");
        std::thread::sleep(Duration::from_millis(10));
    }
}
