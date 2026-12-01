//! Daily notes, the built-in Daily Notes plugin, end to end against the
//! in-memory shell: one note a day, its commands, its links and its
//! settings in the vault (docs/spec-app.md §8). The clock says 2026-11-23
//! (a Monday) unless a test moves it.

use super::*;
use crate::commands::MenuPlace;
use crate::paths::utf16_len;
use crate::plugins::{self, daily};

const T: &str = "2026-11-23";
const TEMPLATE: &str = "# {{title}}\n{{date:dddd}} {{date}} {{time:YYYY}}\n";
/// The plugin's settings in the vault.
const SETTINGS: &str = ".konijn/plugins/daily-notes/settings.json";

fn daily_vault() -> Vec<(&'static str, &'static str)> {
    vec![("Welcome.md", "Hello\n"), ("templates/Daily Note Template.md", TEMPLATE)]
}

fn day_note(day: &str) -> String {
    format!("daily/{day}.md")
}

fn abs(rel: &str) -> String {
    format!("{ROOT}/{rel}")
}

fn config(folder: &str, format: &str, template: &str) -> daily::Config {
    daily::Config { folder: folder.into(), format: format.into(), template: template.into() }
}

/// The UTF-16 offset of line `n`.
fn line_start(text: &str, n: usize) -> u32 {
    text.split('\n').take(n).map(|l| utf16_len(l) as u32 + 1).sum()
}

impl Shell {
    fn open(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }

    /// The editor runs a command on its selection (UTF-16).
    fn run_editor(&mut self, command: &str, anchor: u32, head: u32) {
        let n = self.note();
        let text = (*n.text).clone();
        self.send(Event::Editor(n.id, EditorInput::Run { command: command.into(), text, seen: n.version, anchor, head }));
    }

    fn url(&mut self, url: &str) {
        self.send(Event::OpenUrl(url.into()));
    }

    fn last_notice(&self) -> Option<String> {
        self.notices().last().cloned()
    }

    fn reads_of(&self, path: &str) -> usize {
        self.ops.iter().filter(|o| matches!(o, FsOp::Read { path: p } if p == path)).count()
    }

    /// The files written whole (`FsOp::Put`), in order.
    fn puts(&self) -> Vec<String> {
        self.ops.iter().filter_map(|o| if let FsOp::Put { path, .. } = o { Some(path.clone()) } else { None }).collect()
    }
}

// ----- the commands ------------------------------------------------------------------

#[test]
fn daily_notes_registers_its_commands() {
    let mut shell = Shell::new(&daily_vault());
    let place = |menu, group| Some(MenuPlace { menu, group, submenu: None });
    // (id, name, keys, menu, context)
    type Expected = (&'static str, &'static str, &'static [&'static str], Option<MenuPlace>, Option<&'static str>);
    let expected: [Expected; 6] = [
        ("daily.today", "Today’s Note", &["cmd-shift-enter"], place("Go", "daily"), None),
        ("daily.previous", "Previous Daily Note", &["alt-cmd-left"], place("Go", "daily"), None),
        ("daily.next", "Next Daily Note", &["alt-cmd-right"], place("Go", "daily"), None),
        ("daily.pick", "Daily Note…", &[], place("Go", "daily"), None),
        ("daily.new-block", "New Block", &["cmd-shift-m"], place("File", "daily"), None),
        ("daily.extract-block", "Extract to Page", &["alt-cmd-x"], place("Edit", "block"), Some("Editor")),
    ];
    for (id, name, keys, menu, context) in expected {
        let c = shell.command_view(id);
        let got = (c.name.as_str(), c.category.as_str(), c.keys.iter().map(String::as_str).collect::<Vec<_>>(), c.menu, c.context);
        assert_eq!(got, (name, "Daily Notes", keys.to_vec(), menu, context), "{id}");
        assert_eq!(c.owner, commands::Owner::Core);
        assert!(c.palette && !c.checked);
        assert_eq!(c.enabled, context.is_none(), "{id}: a vault and a note, not the editor");
        assert_eq!(plugins::owner(id).map(|p| p.id), Some("daily-notes"), "{id}: the plugin's");
    }
    // The plugin's six, none of them the core's.
    let ids: Vec<&str> = daily::PLUGIN.commands.iter().map(|c| c.spec.id).collect();
    assert_eq!(ids.len(), 6);
    assert!(expected.iter().all(|e| ids.contains(&e.0)));
    assert!(commands::COMMANDS.iter().all(|c| !c.id.starts_with("daily.")), "not the core's");
    assert_eq!(plugins::all_commands().iter().filter(|c| c.id.starts_with("daily.")).count(), 6);
    // Resume Last Block, Schedule Today and Push One Day are gone.
    for gone in ["daily.resume-block", "daily.schedule-today", "daily.push-day"] {
        assert!(commands::spec(gone).is_none(), "{gone}");
        assert!(shell.view().commands.iter().all(|c| c.id != gone), "{gone}");
    }
    assert_eq!(shell.command_view("daily.today").shortcut.as_deref(), Some("⇧⌘↩"));
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    assert!(shell.command_view("daily.extract-block").enabled);
    // ⇧⌘← stays Select to Line Start; the day steps are on ⌥⌘← and ⌥⌘→.
    assert!(shell.command_view("text.select-line-start").keys.contains(&"cmd-shift-left".to_string()));
    let table = shell.view().keys;
    assert_eq!(table.command_for(&["cmd-shift-left".into()], &["Workspace", "Editor"]), None, "the text system's");
    assert!(table.hotkeys("daily.previous").contains(&"alt-cmd-left"));
    // In the menus after the core commands they follow (no Plugins menu).
    let all = plugins::all_commands();
    let menu = |name: &str| -> Vec<&'static str> { all.iter().filter(|c| c.menu.is_some_and(|m| m.menu == name)).map(|c| c.id).collect() };
    assert_eq!(
        menu("Go"),
        [
            "go.back",
            "go.forward",
            "daily.today",
            "daily.previous",
            "daily.next",
            "daily.pick",
            "list.previous-item",
            "list.next-item",
            "agent.ask",
            "agent.run-skill",
            "agent.new-skill"
        ],
        "the agents' commands end the Go menu"
    );
    let view_order: Vec<String> = shell.view().commands.iter().filter(|c| c.menu.is_some_and(|m| m.menu == "Go")).map(|c| c.id.clone()).collect();
    assert_eq!(view_order, menu("Go"), "the view lists them in that order");
    // Folding and focus: View ▸ the list group, under List.
    let view_list: Vec<&str> = all.iter().filter(|c| c.menu.is_some_and(|m| m.menu == "View" && m.group == "list")).map(|c| c.id).collect();
    assert_eq!(view_list, ["list.fold", "list.unfold", "list.fold-all", "list.unfold-all", "list.focus", "list.unfocus"]);
    assert!(all.iter().filter(|c| c.id.starts_with("list.")).all(|c| matches!(c.category, "List" | "Edit")));
    assert!(all.iter().all(|c| !c.id.starts_with("outline.") && c.category != "Outline"));
    assert_eq!(shell.command_view("list.move-up").name, "Move Item Up");
    assert_eq!(shell.command_view("list.next-item").name, "Next Item");
    assert_eq!(menu("File").last(), Some(&"daily.new-block"));
    // Copy Block Link and Extract to Page: the Edit menu's block group, at its end.
    let edit = menu("Edit");
    assert_eq!(edit[edit.len() - 2..], ["list.copy-link", "daily.extract-block"]);
    assert_eq!(shell.command_view("list.copy-link").menu, place("Edit", "block"));
    assert!(menu("Format").iter().all(|id| !id.starts_with("daily.")), "no schedule group");
    assert!(all.iter().all(|c| c.menu.is_none_or(|m| m.menu != "Plugins")));
    // Its settings in effect: the defaults (nothing in the vault).
    assert_eq!(*shell.view().daily, daily::Config::default());
    // Without a vault, they can't run.
    let shell = Shell::with(&[], &[]);
    assert!(!shell.command_view("daily.today").enabled);
    assert!(!shell.command_view("daily.new-block").enabled);
    assert!(!shell.command_view("daily.pick").enabled);
}

// ----- the plugin's journey -----------------------------------------------------------

#[test]
fn daily_notes_end_to_end() {
    let mut shell = Shell::new(&daily_vault());
    let today = day_note(T);

    // Today's Note: made from the template, then opened.
    shell.cmd("daily.today");
    assert_eq!(shell.note_path(), Some(today.clone()));
    assert_eq!(shell.disk(&today), format!("# {T}\nMonday {T} 2026\n"));
    assert!(shell.rows().contains(&"daily".to_string()));
    // Again: just opened.
    shell.type_text(&format!("# {T}\nedited\n"));
    shell.cmd("file.new-tab");
    shell.cmd("daily.today");
    assert_eq!(shell.view().windows.len(), 2);
    assert_eq!(shell.note_path(), Some(today.clone()), "its window comes forward");
    assert_eq!(shell.disk(&today), format!("# {T}\nedited\n"));

    // New Block: a fresh line at the end of today's note after a blank
    // one, the caret on it, in editing. The note is open here: the editor's
    // text comes first.
    shell.cmd("view.reading");
    shell.cmd("daily.new-block");
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.new-block"));
    shell.run_editor("daily.new-block", 0, 0);
    let page = format!("# {T}\nedited\n\n");
    assert_eq!(*shell.note().text, page);
    assert_eq!(shell.note().caret, Some(utf16_len(&page) as u32));
    assert!(!shell.window().reading);
    assert_eq!(shell.disk(&today), page, "saved at once");
    // From another note: today's opens; the fresh line left takes it.
    shell.open("Welcome.md");
    shell.cmd("daily.new-block");
    assert_eq!(shell.note_path(), Some(today.clone()));
    assert_eq!(*shell.note().text, page);
    assert_eq!(shell.note().caret, Some(utf16_len(&page) as u32));

    // Extract to Page: the caret's block and what is under it become a page
    // next to the note, named for its first line; a link takes its place.
    shell.type_text(&format!("# {T}\nedited\n- First thought #idea\n\t- detail\n\t  more\n- keep\n"));
    let text = shell.note().text;
    shell.run_editor("daily.extract-block", line_start(&text, 2) + 4, line_start(&text, 2) + 4);
    let extracted = "daily/First thought.md";
    assert_eq!(shell.disk(extracted), "---\ntags:\n  - idea\n---\n- detail\n  more\n");
    assert_eq!(*shell.note().text, format!("# {T}\nedited\n- [[First thought]]\n- keep\n"));
    assert_eq!(shell.note_path(), Some(today.clone()), "the note stays open");
    assert_eq!(shell.last_notice().as_deref(), Some("Extracted to [[First thought]]"));
    assert_eq!(shell.disk(&today), format!("# {T}\nedited\n- [[First thought]]\n- keep\n"), "saved");

    // Previous / Next Daily Note: the nearest days with notes.
    shell.put("/v/daily/2020-01-01.md", "old");
    shell.put("/v/daily/2099-12-31.md", "future");
    shell.watch(true, &["daily/2020-01-01.md", "daily/2099-12-31.md"]);
    // From a note that isn't a day's (the page, next to the days): around today.
    shell.open(extracted);
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2099-12-31.md"));
    shell.open(&today);
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01.md"));
    shell.cmd("daily.previous");
    assert_eq!(shell.last_notice().as_deref(), Some("No earlier daily note"));
    shell.cmd("daily.next");
    assert_eq!(shell.note_path(), Some(today.clone()));
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2099-12-31.md"));
    shell.cmd("daily.next");
    assert_eq!(shell.last_notice().as_deref(), Some("No later daily note"));

    // Daily Note…: the days, newest first, today selected; the page isn't one.
    shell.cmd("daily.pick");
    let v = shell.view();
    let s = v.switcher.as_ref().unwrap();
    assert_eq!((s.kind, s.placeholder, s.selected), (SwitcherKind::Days, "Find a day…", Some(1)));
    let rows: Vec<(&str, Option<&str>)> = s.rows.iter().map(|r| (r.title.as_str(), r.detail.as_deref())).collect();
    assert_eq!(rows, [("Thursday, 31 December 2099", None), ("Monday, 23 November 2026", Some("Today")), ("Wednesday, 1 January 2020", None)]);
    shell.send(Event::Switcher(SwitcherInput::Choose { index: 2, new_window: false }));
    assert!(shell.view().switcher.is_none());
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01.md"));
    // Dismissed: nothing happens.
    let ops = shell.ops.len();
    shell.cmd("daily.pick");
    shell.send(Event::Switcher(SwitcherInput::Close));
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01.md"));
    assert!(shell.ops[ops..].iter().all(|o| !matches!(o, FsOp::Read { .. } | FsOp::Create { .. })));

    // Links (the plugin's).
    shell.url("konijn://plugin/daily-notes/today?day=2001-02-03");
    assert_eq!(shell.note_path(), Some(day_note("2001-02-03")));
    assert_eq!(shell.disk(&day_note("2001-02-03")), "# 2001-02-03\nSaturday 2001-02-03 2026\n");
    shell.url("konijn://plugin/daily-notes/new-block/");
    assert_eq!(shell.note_path(), Some(today.clone()));
    assert!(shell.note().text.ends_with("- keep\n\n"), "{}", shell.note().text);
    // Resume Last Block's link is gone; links not of daily notes: nothing happens.
    let (ops, version) = (shell.ops.len(), shell.note().version);
    shell.url("konijn://plugin/daily-notes/resume-block");
    shell.url("konijn://daily/resume-block");
    shell.url("konijn://plugin/nobody/today");
    shell.url("konijn://task/abc");
    assert_eq!(shell.note_path(), Some(today));
    assert_eq!((shell.ops.len(), shell.note().version), (ops, version));
}

// ----- the settings, kept in the vault ---------------------------------------------------

#[test]
fn the_settings_are_read_from_the_vault() {
    assert_eq!(daily::PLUGIN.settings_path(), SETTINGS);
    let mut files = daily_vault();
    files.push((SETTINGS, "{\n  \"folder\": \"/journal/\",\n  \"format\": \"YYYY-MM-DD\"\n}"));
    let mut shell = Shell::new(&files);
    assert_eq!(*shell.view().daily, config("journal", "YYYY-MM-DD", daily::TEMPLATE), "one left out: its default");
    assert_eq!(shell.reads_of(&abs(SETTINGS)), 1);
    assert_eq!(shell.reads_of(&abs(".larch/plugins/daily-notes/settings.json")), 0, "found: the older names aren't looked at");
    assert!(shell.puts().is_empty(), "nothing written");
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    assert_eq!(shell.disk("journal/2026-11-23.md"), format!("# {T}\nMonday {T} 2026\n"));
    // Read again each time the vault opens: changed elsewhere (the iPhone), taken.
    shell.put(&abs(SETTINGS), r#"{"folder": "elsewhere"}"#);
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert_eq!(shell.reads_of(&abs(SETTINGS)), 2);
    assert_eq!(*shell.view().daily, config("elsewhere", daily::FORMAT, daily::TEMPLATE));
    // Not this device's: settings.json doesn't get them.
    shell.advance(500);
    assert!(!shell.store["settings.json"].contains("daily_"));
    // Another vault: its own (none: the defaults).
    shell.folders.insert("/w".into());
    shell.put("/w/a.md", "a\n");
    shell.send(Event::OpenVault { path: "/w".into(), note: None });
    assert_eq!(*shell.view().daily, daily::Config::default());

    // The vault's win over what this device's settings.json had.
    let shell = Shell::with(&files, &[("settings.json", r#"{"vault": "/v", "daily_folder": "notes"}"#)]);
    assert_eq!(shell.view().daily.folder, "journal");
    assert!(shell.puts().is_empty());
}

#[test]
fn settings_kept_under_the_apps_older_names_are_carried_over() {
    let larch = ".larch/plugins/daily-notes/settings.json";
    let safire = ".safire/plugins/daily-notes/settings.json";
    let mut files = daily_vault();
    files.push((larch, r#"{"template": " /Templates/Day.md ", "format": "DD.MM.YYYY"}"#));
    files.push((safire, r#"{"folder": "safire"}"#));
    let mut shell = Shell::new(&files);
    let c = config(daily::FOLDER, "DD.MM.YYYY", "Templates/Day.md");
    assert_eq!(*shell.view().daily, c);
    // The newest name first: Konijn's, then Larch's; Safire's isn't needed.
    assert_eq!((shell.reads_of(&abs(SETTINGS)), shell.reads_of(&abs(larch)), shell.reads_of(&abs(safire))), (1, 1, 0));
    // Written under Konijn's name; the old file stays as it was.
    assert_eq!(shell.puts(), [abs(SETTINGS)]);
    assert_eq!(shell.disk(SETTINGS), c.to_json());
    assert_eq!(daily::Config::from_json(&shell.disk(SETTINGS)), Some(c.clone()));
    assert!(shell.exists(larch));
    // No template there: an empty note.
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("daily/23.11.2026.md"));
    assert_eq!(shell.disk("daily/23.11.2026.md"), "");
    // Next time, Konijn's file: nothing carried over again.
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert_eq!(shell.reads_of(&abs(larch)), 1);
    assert_eq!(shell.puts().len(), 1);
    assert_eq!(*shell.view().daily, c);

    // Only Safire's: those.
    let mut files = daily_vault();
    files.push((safire, r#"{"folder": "safire"}"#));
    let shell = Shell::new(&files);
    assert_eq!(*shell.view().daily, config("safire", daily::FORMAT, daily::TEMPLATE));
    assert_eq!(shell.disk(SETTINGS), shell.view().daily.to_json());
}

#[test]
fn this_devices_old_settings_are_carried_over_into_the_vault() {
    let store = r#"{"vault": "/v", "daily_folder": " Days/ ", "daily_format": "YYYY/MM/YYYY-MM-DD"}"#;
    let mut shell = Shell::with(&daily_vault(), &[("settings.json", store)]);
    let c = config("Days", "YYYY/MM/YYYY-MM-DD", daily::TEMPLATE);
    assert_eq!(*shell.view().daily, c);
    // The vault was looked in first, under every name.
    for f in daily::SETTINGS_FILES {
        assert_eq!(shell.reads_of(&abs(f)), 1, "{f}");
    }
    assert_eq!(shell.puts(), [abs(SETTINGS)]);
    assert_eq!(shell.disk(SETTINGS), c.to_json(), "written to the vault");
    // settings.json keeps its keys, untouched.
    assert_eq!(shell.view().settings.extra.get("daily_folder"), Some(&serde_json::Value::String(" Days/ ".into())));
    // A pattern with folders: they are made.
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("Days/2026/11/2026-11-23.md"));
    assert_eq!(shell.disk("Days/2026/11/2026-11-23.md"), format!("# {T}\nMonday {T} 2026\n"));

    // The next launch reads the vault's file and writes nothing.
    let written = shell.disk(SETTINGS);
    let again = Shell::with(&[(SETTINGS, written.as_str())], &[("settings.json", store)]);
    assert_eq!(*again.view().daily, c);
    assert!(again.puts().is_empty());
}

#[test]
fn without_settings_anywhere_the_defaults_are_used_and_nothing_is_written() {
    assert_eq!((daily::FOLDER, daily::FORMAT, daily::TEMPLATE), ("daily", "YYYY-MM-DD", "templates/Daily Note Template.md"));
    let mut shell = Shell::new(&daily_vault());
    assert_eq!(*shell.view().daily, config(daily::FOLDER, daily::FORMAT, daily::TEMPLATE));
    for f in daily::SETTINGS_FILES {
        assert_eq!(shell.reads_of(&abs(f)), 1, "{f}");
    }
    assert!(shell.puts().is_empty());
    assert!(!shell.exists(SETTINGS));
    // Looked for again next time.
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert_eq!(shell.reads_of(&abs(SETTINGS)), 2);
    assert!(shell.puts().is_empty());
}

#[test]
fn a_settings_edit_writes_the_vaults_file() {
    let mut shell = Shell::new(&daily_vault());
    // Trimmed, slashes around the folder dropped.
    shell.send(Event::Settings(SettingsEdit::DailyFolder(" /journal/ ".into())));
    let c = config("journal", daily::FORMAT, daily::TEMPLATE);
    assert_eq!(*shell.view().daily, c);
    assert_eq!(shell.disk(SETTINGS), c.to_json());
    let view = shell.view().daily;
    shell.send(Event::Settings(SettingsEdit::DailyFormat(" YYYY/MM/YYYY-MM-DD ".into())));
    assert!(!Arc::ptr_eq(&view, &shell.view().daily), "a new one when they change");
    assert_eq!(shell.puts().len(), 2);
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026/11/2026-11-23.md"));
    assert_eq!(shell.disk("journal/2026/11/2026-11-23.md"), format!("# {T}\nMonday {T} 2026\n"));
    // New Block edits it.
    shell.open("Welcome.md");
    shell.cmd("daily.new-block");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026/11/2026-11-23.md"));
    assert_eq!(*shell.note().text, format!("# {T}\nMonday {T} 2026\n\n"));
    assert!(shell.notices().is_empty());
    // No template: an empty note.
    shell.send(Event::Settings(SettingsEdit::DailyTemplate("".into())));
    shell.url("konijn://daily/today?day=2026-01-05");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026/01/2026-01-05.md"));
    assert_eq!(shell.disk("journal/2026/01/2026-01-05.md"), "");
    // Days in folders step from day to day too.
    shell.cmd("daily.previous");
    assert_eq!(shell.last_notice().as_deref(), Some("No earlier daily note"));
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026/11/2026-11-23.md"));
    // An empty pattern is the default.
    shell.send(Event::Settings(SettingsEdit::DailyFormat("  ".into())));
    assert_eq!(*shell.view().daily, config("journal", daily::FORMAT, ""));
    shell.send(Event::Settings(SettingsEdit::DailyFormat("YYYY/MM/YYYY-MM-DD".into())));
    // In the vault, not in this device's settings.json.
    shell.advance(500);
    assert!(!shell.store["settings.json"].contains("daily_"));
    let written = shell.disk(SETTINGS);
    let again = Shell::new(&[(SETTINGS, written.as_str())]);
    assert_eq!(*again.view().daily, config("journal", "YYYY/MM/YYYY-MM-DD", ""));

    // Without a vault there is nowhere to keep them: nothing changes.
    let mut shell = Shell::with(&[], &[]);
    shell.send(Event::Settings(SettingsEdit::DailyFolder("journal".into())));
    assert_eq!(*shell.view().daily, daily::Config::default());
    assert!(shell.puts().is_empty());
}

#[test]
fn commands_wait_for_the_vaults_settings() {
    let mut files = daily_vault();
    files.push((SETTINGS, r#"{"folder": "journal"}"#));
    let mut shell = Shell::bare(&files, &[("settings.json", r#"{"vault": "/v"}"#)]);
    // The settings are slow to read: Today's Note waits for them.
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.contains("/.konijn/plugins/"));
    shell.send(Event::Start { seed: 3, now: time(0) });
    shell.cmd("daily.today");
    assert_eq!(*shell.view().daily, daily::Config::default(), "the defaults meanwhile");
    assert!(!shell.ops.iter().any(|o| matches!(o, FsOp::Create { .. } | FsOp::CreateFolder { .. })), "nothing made yet");
    shell.release();
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    assert!(!shell.exists(&day_note(T)), "not where the defaults put it");
}

// ----- more journeys ----------------------------------------------------------------------

#[test]
fn extract_to_page_needs_the_editors_selection() {
    let mut shell = Shell::new(&vault());
    shell.open("Projects/Old.md");
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    // From a menu or a key: the shell is asked to send it with its selection.
    shell.cmd("daily.extract-block");
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.extract-block"));
    // No selection and not in a block, or only spaces selected: nothing.
    shell.run_editor("daily.extract-block", 4, 4);
    shell.run_editor("daily.extract-block", 3, 4);
    assert_eq!(shell.notices(), ["Select text, or put the caret in a block, to extract it"], "once");
    assert!(shell.ops.iter().all(|o| !matches!(o, FsOp::Create { .. })));
    // A selection: its first line names the page (in the note's folder, any
    // folder), the rest is the page; a link takes its place.
    shell.run_editor("daily.extract-block", 4, 13);
    assert_eq!(shell.disk("Projects/two.md"), "three\n");
    assert_eq!(shell.disk("Projects/Old.md"), "one\n[[two]]\nfour\n");
    assert!(!shell.exists(&day_note(T)), "no day note is made");
    // A long first line names it in part and opens it whole.
    shell.type_text("- [ ] a block whose first line is far too long to be the name of a page in any sensible vault at all\n\t- [ ] sub\n");
    shell.run_editor("daily.extract-block", 2, 2);
    let name = "a block whose first line is far too long to be the name of a page in any";
    assert_eq!(shell.disk(&format!("Projects/{name}.md")), "- a block whose first line is far too long to be the name of a page in any sensible vault at all\n- [ ] sub\n");
    assert_eq!(*shell.note().text, format!("- [ ] [[{name}]]\n"), "the item keeps its box");
}

#[test]
fn extract_from_a_daily_note_puts_the_page_next_to_it() {
    let mut shell = Shell::new(&[
        ("templates/Daily Note Template.md", TEMPLATE),
        ("daily/2026-11-20.md", "a 😀 b\nrest\n"),
        ("daily/2026-11-21/Notes.md", "- from a day's folder of before\n"),
    ]);
    shell.open("daily/2026-11-20.md");
    // UTF-16 offsets: the emoji is two units.
    shell.run_editor("daily.extract-block", 2, 6);
    assert_eq!(shell.disk("daily/😀 b.md"), "");
    assert_eq!(shell.disk("daily/2026-11-20.md"), "a [[😀 b]]\nrest\n");
    let creates: Vec<&str> = shell.ops.iter().filter_map(|o| if let FsOp::Create { base, .. } = o { Some(base.as_str()) } else { None }).collect();
    assert_eq!(creates, ["😀 b"], "the page only");
    // A note in a folder named for a day isn't a day's: no day note is made for it.
    shell.open("daily/2026-11-21/Notes.md");
    shell.run_editor("daily.extract-block", 4, 4);
    assert_eq!(shell.disk("daily/2026-11-21/from a day's folder of before.md"), "");
    assert_eq!(shell.disk("daily/2026-11-21/Notes.md"), "- [[from a day's folder of before]]\n");
    assert!(!shell.exists("daily/2026-11-21.md"));
    assert!(!shell.exists("daily/2026-11-21/2026-11-21.md"));
}

#[test]
fn an_editor_behind_the_core_doesnt_run_on_a_stale_selection() {
    let mut shell = Shell::new(&[("N.md", "a\nb\n")]);
    let (id, seen) = (shell.note().id, shell.note().version);
    // The disk changes; the core takes it; the editor hasn't seen it yet.
    shell.put("/v/N.md", "a\nb\nc\n");
    shell.advance(1000);
    shell.send(Event::Editor(id, EditorInput::Run { command: "daily.extract-block".into(), text: "A\nb\n".into(), seen, anchor: 0, head: 1 }));
    assert_eq!(shell.platform.last(), Some(&PlatformOp::Beep));
    assert!(!shell.exists("Untitled.md"));
    assert_eq!(*shell.note().text, "A\nb\nc\n", "its text is merged in");
}

#[test]
fn today_follows_the_clock_and_steps_over_gaps() {
    let mut shell = Shell::new(&[
        ("daily/2026-11-20.md", "fri"),
        // Not days' notes: skipped.
        ("daily/2026-11-22/2026-11-22.md", "a day's folder of before"),
        ("daily/2026-11-22/Older.md", "x"),
        ("daily/Ideas.md", "y"),
    ]);
    shell.cmd("daily.today");
    assert_eq!(shell.disk(&day_note(T)), "", "no template: empty");
    // Midnight passes.
    shell.date = (2026, 11, 24);
    shell.cmd("daily.today");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-24")));
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // The 22nd has no note of its own: stepped over.
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-20")));
    shell.cmd("daily.next");
    shell.cmd("daily.next");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-24")));
    // From a note that isn't a day's: around today.
    shell.open("daily/2026-11-22/Older.md");
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // A bad day in a link does nothing.
    let ops = shell.ops.len();
    shell.url("konijn://daily/today?day=2026-02-30");
    shell.url("konijn://daily/today?day=tomorrow");
    assert_eq!(shell.ops.len(), ops);
    shell.url("larch://daily/today");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-24")));
}

#[test]
fn the_day_picker_filters_and_makes_today() {
    let mut shell = Shell::new(&[
        ("templates/Daily Note Template.md", TEMPLATE),
        ("daily/2026-11-20.md", "fri"),
        ("daily/2026-11-21.md", "sat"),
        ("daily/2026-11-21/a.md", "not a day"),
    ]);
    shell.cmd("daily.pick");
    let s = shell.view().switcher.unwrap();
    let rows: Vec<(&str, Option<&str>)> = s.rows.iter().map(|r| (r.id.as_str(), r.detail.as_deref())).collect();
    assert_eq!(rows, [(T, Some("Today, new")), ("2026-11-21", None), ("2026-11-20", None)]);
    assert_eq!(s.selected, Some(0));
    // Daily Note… again closes it.
    shell.cmd("daily.pick");
    assert!(shell.view().switcher.is_none());
    // Typing filters by title, best first.
    shell.send(Event::Switcher(SwitcherInput::Open(SwitcherKind::Days)));
    shell.send(Event::Switcher(SwitcherInput::Query("fri".into())));
    let s = shell.view().switcher.unwrap();
    assert_eq!(s.rows.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["2026-11-20"]);
    shell.send(Event::Switcher(SwitcherInput::Query("today".into())));
    assert_eq!(shell.view().switcher.unwrap().rows[0].id, T, "or by detail");
    shell.send(Event::Switcher(SwitcherInput::Query("sat".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("daily/2026-11-21.md"));
    // Today, new: made from the template.
    shell.cmd("daily.pick");
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.note_path(), Some(day_note(T)));
    assert_eq!(shell.disk(&day_note(T)), format!("# {T}\nMonday {T} 2026\n"));
}

#[test]
fn the_palette_hands_editor_commands_to_the_shell() {
    let mut shell = Shell::new(&daily_vault());
    shell.send(Event::Focus(Focus { area: FocusArea::Other, in_table: false }));
    shell.cmd("file.command-palette");
    let rows = shell.view().switcher.unwrap().rows;
    assert!(rows.iter().any(|r| r.id == "daily.today" && r.subtitle.as_deref() == Some("Daily Notes")));
    assert!(rows.iter().all(|r| r.id != "daily.extract-block"), "not from outside the editor");
    shell.send(Event::Switcher(SwitcherInput::Close));
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    shell.cmd("file.command-palette");
    shell.send(Event::Switcher(SwitcherInput::Query("extract to page".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.extract-block"));
    // The shell answers with the editor's state; the selection becomes a page.
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    shell.run_editor("daily.extract-block", 0, 5);
    assert_eq!(shell.disk("Hello.md"), "");
    assert_eq!(*shell.note().text, "[[Hello]]\n");
    assert_eq!(shell.disk("Welcome.md"), "[[Hello]]\n");
    assert_eq!(shell.view().switcher.as_ref().map(|s| s.kind), None);
}

#[test]
fn new_block_takes_the_editors_text_when_the_page_is_open() {
    let mut shell = Shell::new(&daily_vault());
    shell.cmd("daily.new-block");
    let page = day_note(T);
    let made = format!("# {T}\nMonday {T} 2026\n\n");
    assert_eq!(*shell.note().text, made);
    // Typed, not yet handed over: the core still has the fresh line.
    shell.cmd("daily.new-block");
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.new-block"));
    let n = shell.note();
    let typed = format!("# {T}\nMonday {T} 2026\n\nhalf a thought");
    shell.send(Event::Editor(n.id, EditorInput::Run { command: "daily.new-block".into(), text: typed.clone(), seen: n.version, anchor: 3, head: 3 }));
    let note = shell.note();
    assert_eq!(*note.text, format!("{typed}\n\n"));
    assert_eq!(merge::apply_edits(&typed, &note.edits), *note.text, "edits from the editor's text");
    assert_eq!(note.caret, Some(utf16_len(&note.text) as u32));
    assert_eq!(shell.disk(&page), format!("{typed}\n\n"));
    assert!(note.banner.is_none(), "no conflict");
    assert!(!shell.files.keys().any(|p| p.contains("conflict")));
}

#[test]
fn new_links_and_old_ones_open_the_same_things() {
    let mut shell = Shell::new(&daily_vault());
    shell.url("konijn://daily/new-block");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    assert!(shell.note().text.ends_with("2026\n\n"));
    shell.open("Welcome.md");
    shell.url("safire://plugin/daily-notes/new-block");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    shell.url("konijn://daily/today?day=2001-02-03");
    assert_eq!(shell.note_path(), Some(day_note("2001-02-03")));
    shell.url("konijn://daily/today");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // An unknown action, or one that is gone, does nothing.
    let ops = shell.ops.len();
    shell.url("konijn://daily/yesterday");
    shell.url("konijn://daily/resume-block");
    assert_eq!(shell.ops.len(), ops);
    assert_eq!(shell.note_path(), Some(day_note(T)));
}

#[test]
fn a_command_after_another_waits_its_turn() {
    let mut shell = Shell::new(&daily_vault());
    shell.hold = |op| matches!(op, FsOp::Create { .. });
    shell.cmd("daily.new-block");
    shell.cmd("daily.today");
    assert_eq!(shell.held.len(), 1, "the day note is being made; the second waits");
    shell.release();
    assert_eq!(shell.note_path(), Some(day_note(T)));
    assert!(shell.note().text.ends_with("2026\n\n"));
    // A failed create says so and goes no further.
    shell.date = (2026, 11, 24);
    shell.hold = |op| matches!(op, FsOp::Create { .. });
    shell.cmd("daily.new-block");
    let mut req = shell.held.remove(0);
    let effects = shell.core.resolve(&mut req, FsOutput::Failed("disk full".into())).unwrap();
    shell.run(effects);
    shell.hold = never;
    assert_eq!(shell.note_path(), Some(day_note(T)));
    assert!(shell.last_notice().is_some_and(|n| n.contains("disk full")), "{:?}", shell.last_notice());
}
