//! Daily notes and their blocks, end to end against the in-memory shell: the
//! Swift `DailyNotesTests` (docs/spec-app.md §8.5), and more. The clock says
//! 2026-11-23 (a Monday) unless a test moves it.

use super::*;
use crate::commands::MenuPlace;
use crate::paths::utf16_len;
use crate::settings::{DAILY_FOLDER, DAILY_FORMAT, DAILY_TEMPLATE};

const T: &str = "2026-11-23";
const TEMPLATE: &str = "# {{title}}\n{{date:dddd}} {{date}} {{time:YYYY}}\n";

fn daily_vault() -> Vec<(&'static str, &'static str)> {
    vec![("Welcome.md", "Hello\n"), ("templates/Daily Note Template.md", TEMPLATE)]
}

fn day_note(day: &str) -> String {
    format!("daily/{day}/{day}.md")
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
}

// ----- the commands ------------------------------------------------------------------

#[test]
fn daily_notes_registers_its_commands() {
    let mut shell = Shell::new(&daily_vault());
    let place = |menu, group| Some(MenuPlace { menu, group, submenu: None });
    // (id, name, keys, menu, context)
    type Expected = (&'static str, &'static str, &'static [&'static str], Option<MenuPlace>, Option<&'static str>);
    let expected: [Expected; 9] = [
        ("daily.today", "Today’s Note", &["cmd-shift-enter"], place("Go", "daily"), None),
        ("daily.previous", "Previous Daily Note", &["alt-cmd-left"], place("Go", "daily"), None),
        ("daily.next", "Next Daily Note", &["alt-cmd-right"], place("Go", "daily"), None),
        ("daily.pick", "Daily Note…", &[], place("Go", "daily"), None),
        ("daily.new-block", "New Block", &["cmd-shift-m"], place("File", "daily"), None),
        ("daily.resume-block", "Resume Last Block", &["cmd-shift-j"], place("Go", "blocks"), None),
        ("daily.extract-block", "Extract to Page", &["alt-cmd-x"], place("Edit", "daily"), Some("Editor")),
        ("daily.schedule-today", "Schedule Today", &[], place("Format", "schedule"), Some("Editor")),
        ("daily.push-day", "Push One Day", &[], place("Format", "schedule"), Some("Editor")),
    ];
    for (id, name, keys, menu, context) in expected {
        let c = shell.command_view(id);
        let got = (c.name.as_str(), c.category.as_str(), c.keys.iter().map(String::as_str).collect::<Vec<_>>(), c.menu, c.context);
        assert_eq!(got, (name, "Daily Notes", keys.to_vec(), menu, context), "{id}");
        assert_eq!(c.owner, commands::Owner::Core);
        assert!(c.palette && !c.checked);
        assert_eq!(c.enabled, context.is_none(), "{id}: a vault and a note, not the editor");
    }
    assert_eq!(shell.command_view("daily.today").shortcut.as_deref(), Some("⇧⌘↩"));
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    assert!(shell.command_view("daily.extract-block").enabled);
    // ⇧⌘← stays Select to Line Start; the day steps are on ⌥⌘← and ⌥⌘→.
    assert!(shell.command_view("text.select-line-start").keys.contains(&"cmd-shift-left".to_string()));
    let table = shell.view().keys;
    assert_eq!(table.command_for(&["cmd-shift-left".into()], &["Workspace", "Editor"]), None, "the text system's");
    assert!(table.hotkeys("daily.previous").contains(&"alt-cmd-left"));
    // At the end of their menus, in their groups (no Plugins menu).
    let menu = |name: &str| -> Vec<&'static str> {
        commands::COMMANDS.iter().filter(|c| c.menu.is_some_and(|m| m.menu == name)).map(|c| c.id).collect()
    };
    assert_eq!(
        menu("Go"),
        [
            "go.back",
            "go.forward",
            "daily.today",
            "daily.previous",
            "daily.next",
            "daily.pick",
            "daily.resume-block",
            "list.previous-item",
            "list.next-item",
            "agent.ask",
            "agent.run-skill",
            "agent.new-skill"
        ],
        "the agents' commands end the Go menu"
    );
    // Folding and focus: View ▸ the list group, under List.
    let view_list: Vec<&str> =
        commands::COMMANDS.iter().filter(|c| c.menu.is_some_and(|m| m.menu == "View" && m.group == "list")).map(|c| c.id).collect();
    assert_eq!(view_list, ["list.fold", "list.unfold", "list.fold-all", "list.unfold-all", "list.focus", "list.unfocus"]);
    assert!(commands::COMMANDS.iter().filter(|c| c.id.starts_with("list.")).all(|c| matches!(c.category, "List" | "Edit")));
    assert!(commands::COMMANDS.iter().all(|c| !c.id.starts_with("outline.") && c.category != "Outline"));
    assert_eq!(shell.command_view("list.move-up").name, "Move Item Up");
    assert_eq!(shell.command_view("list.next-item").name, "Next Item");
    assert_eq!(menu("File").last(), Some(&"daily.new-block"));
    assert_eq!(menu("Edit").last(), Some(&"daily.extract-block"));
    assert_eq!(menu("Format")[menu("Format").len() - 2..], ["daily.schedule-today", "daily.push-day"]);
    assert!(commands::COMMANDS.iter().all(|c| c.menu.is_none_or(|m| m.menu != "Plugins")));
    // Its settings and their defaults.
    let s = shell.view().settings;
    assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()), (DAILY_FOLDER, DAILY_FORMAT, DAILY_TEMPLATE));
    assert_eq!((DAILY_FOLDER, DAILY_FORMAT, DAILY_TEMPLATE), ("daily", "YYYY-MM-DD/YYYY-MM-DD", "templates/Daily Note Template.md"));
    // Without a vault, they can't run.
    let shell = Shell::with(&[], &[]);
    assert!(!shell.command_view("daily.today").enabled);
    assert!(!shell.command_view("daily.resume-block").enabled);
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

    // New Block: a fresh line at the end of today's page after a blank
    // one, the caret on it, in editing. The page is open here: the editor's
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
    // From another note: the page opens; the fresh line left takes it.
    shell.open("Welcome.md");
    shell.cmd("daily.new-block");
    assert_eq!(shell.note_path(), Some(today.clone()));
    assert_eq!(*shell.note().text, page);
    assert_eq!(shell.note().caret, Some(utf16_len(&page) as u32));

    // Resume Last Block: the caret at the end of the page's text.
    shell.type_text(&format!("# {T}\nedited\n- First thought\n\n"));
    shell.cmd("daily.resume-block");
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.resume-block"));
    let version = shell.note().version;
    shell.run_editor("daily.resume-block", 0, 0);
    let note = shell.note();
    assert_eq!(*note.text, format!("# {T}\nedited\n- First thought\n\n"), "only the caret moves");
    assert_eq!(note.version, version + 1);
    assert_eq!(note.caret, Some(utf16_len(&format!("# {T}\nedited\n- First thought")) as u32));

    // Extract to Page: the caret's block and what is under it become a page
    // next to the note, named for its first line; a link takes its place.
    shell.type_text(&format!("# {T}\nedited\n- First thought #idea\n\t- detail\n\t  more\n- keep\n"));
    let text = shell.note().text;
    shell.run_editor("daily.extract-block", line_start(&text, 2) + 4, line_start(&text, 2) + 4);
    let extracted = format!("daily/{T}/First thought.md");
    assert_eq!(shell.disk(&extracted), "---\ntags:\n  - idea\n---\n- detail\n  more\n");
    assert_eq!(*shell.note().text, format!("# {T}\nedited\n- [[First thought]]\n- keep\n"));
    assert_eq!(shell.note_path(), Some(today.clone()), "the note stays open");
    assert_eq!(shell.last_notice().as_deref(), Some("Extracted to [[First thought]]"));
    assert_eq!(shell.disk(&today), format!("# {T}\nedited\n- [[First thought]]\n- keep\n"), "saved");

    // Schedule Today / Push One Day: ⏳ on the caret's line.
    shell.put("/v/Tasks.md", "- [ ] Buy milk 📅 2026-12-01 ^abc\nplain line\n  * [/] going ⏳ 2026-01-31\n\n");
    shell.watch(true, &["Tasks.md"]);
    shell.open("Tasks.md");
    shell.run_editor("daily.schedule-today", 0, 0);
    let first = format!("- [ ] Buy milk ⏳ {T} 📅 2026-12-01 ^abc");
    assert!(shell.note().text.starts_with(&format!("{first}\n")), "{}", shell.note().text);
    assert_eq!(shell.note().caret, Some(utf16_len(&first) as u32));
    assert_eq!(shell.note().kind, ContentKind::Edit);
    assert!(shell.disk("Tasks.md").starts_with(&first), "saved at once");
    shell.run_editor("daily.push-day", 3, 3);
    assert!(shell.note().text.starts_with("- [ ] Buy milk ⏳ 2026-11-24 📅 2026-12-01 ^abc\n"));
    let text = shell.note().text;
    let line1 = line_start(&text, 1);
    shell.run_editor("daily.schedule-today", line1, line1 + 3);
    let text = shell.note().text;
    assert!(text.contains(&format!("\n- [ ] plain line ⏳ {T}\n")), "{text}");
    assert_eq!(shell.note().caret, Some(line_start(&text, 2) - 1), "at the end of its line");
    let line2 = line_start(&text, 2);
    shell.run_editor("daily.push-day", line2 + 2, line2);
    assert!(shell.note().text.contains("\n  * [/] going ⏳ 2026-02-01\n"));
    // A blank line stays as it is.
    let text = shell.note().text;
    let version = shell.note().version;
    let line3 = line_start(&text, 3);
    shell.run_editor("daily.schedule-today", line3, line3);
    assert_eq!(shell.note().version, version);

    // Previous / Next Daily Note: the nearest days with notes.
    shell.put("/v/daily/2020-01-01/2020-01-01.md", "old");
    shell.put("/v/daily/2099-12-31/Some block.md", "future");
    shell.watch(true, &["daily/2020-01-01/2020-01-01.md", "daily/2099-12-31/Some block.md"]);
    // From a note that isn't a daily note: around today.
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2099-12-31/Some block.md"));
    shell.open(&today);
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01/2020-01-01.md"));
    shell.cmd("daily.previous");
    assert_eq!(shell.last_notice().as_deref(), Some("No earlier daily note"));
    shell.cmd("daily.next");
    assert_eq!(shell.note_path(), Some(today.clone()));
    // A day without its note opens its latest block.
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2099-12-31/Some block.md"));
    shell.cmd("daily.next");
    assert_eq!(shell.last_notice().as_deref(), Some("No later daily note"));

    // Daily Note…: newest first, today selected.
    shell.cmd("daily.pick");
    let v = shell.view();
    let s = v.switcher.as_ref().unwrap();
    assert_eq!((s.kind, s.placeholder, s.selected), (SwitcherKind::Days, "Find a day…", Some(1)));
    let rows: Vec<(&str, Option<&str>)> = s.rows.iter().map(|r| (r.title.as_str(), r.detail.as_deref())).collect();
    assert_eq!(
        rows,
        [("Thursday, 31 December 2099", Some("1 note")), ("Monday, 23 November 2026", Some("Today")), ("Wednesday, 1 January 2020", None)]
    );
    shell.send(Event::Switcher(SwitcherInput::Choose { index: 2, new_window: false }));
    assert!(shell.view().switcher.is_none());
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01/2020-01-01.md"));
    // Dismissed: nothing happens.
    let ops = shell.ops.len();
    shell.cmd("daily.pick");
    shell.send(Event::Switcher(SwitcherInput::Close));
    assert_eq!(shell.note_path().as_deref(), Some("daily/2020-01-01/2020-01-01.md"));
    assert!(shell.ops[ops..].iter().all(|o| !matches!(o, FsOp::Read { .. } | FsOp::Create { .. })));

    // Links (the plugin's).
    shell.url("konijn://plugin/daily-notes/today?day=2001-02-03");
    assert_eq!(shell.note_path(), Some(day_note("2001-02-03")));
    assert_eq!(shell.disk(&day_note("2001-02-03")), "# 2001-02-03\nSaturday 2001-02-03 2026\n");
    shell.url("konijn://plugin/daily-notes/new-block/");
    assert_eq!(shell.note_path(), Some(today.clone()));
    assert!(shell.note().text.ends_with("- keep\n\n"), "{}", shell.note().text);
    shell.url("konijn://plugin/daily-notes/resume-block");
    assert_eq!(shell.note_path(), Some(today.clone()));
    // Not a link of daily notes: nothing happens.
    shell.url("konijn://plugin/nobody/today");
    shell.url("konijn://task/abc");
    assert_eq!(shell.note_path(), Some(today));
}

#[test]
fn daily_notes_with_one_file_per_day() {
    let mut shell = Shell::new(&daily_vault());
    shell.send(Event::Settings(SettingsEdit::DailyFormat("YYYY-MM-DD".into())));
    shell.send(Event::Settings(SettingsEdit::DailyFolder(" /journal/ ".into())));
    shell.advance(500);
    let saved = settings::Settings::from_json(&shell.store["settings.json"]).unwrap();
    assert_eq!((saved.daily_folder.as_str(), saved.daily_format.as_str()), ("/journal/", "YYYY-MM-DD"));
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    assert_eq!(shell.disk("journal/2026-11-23.md"), format!("# {T}\nMonday {T} 2026\n"));
    // New Block edits the page: one file a day too.
    shell.open("Welcome.md");
    shell.cmd("daily.new-block");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    assert_eq!(*shell.note().text, format!("# {T}\nMonday {T} 2026\n\n"));
    assert!(shell.notices().is_empty());
    // No template: an empty note.
    shell.send(Event::Settings(SettingsEdit::DailyTemplate("".into())));
    shell.url("konijn://daily/today?day=2026-01-05");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-01-05.md"));
    assert_eq!(shell.disk("journal/2026-01-05.md"), "");
    // Single files step from day to day too.
    shell.cmd("daily.previous");
    assert_eq!(shell.last_notice().as_deref(), Some("No earlier daily note"));
    shell.cmd("daily.next");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    // The settings survive a restart.
    shell.advance(500);
    let store: Vec<(&str, &str)> = shell.store.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
    let again = Shell::with(&daily_vault(), &store);
    let s = again.view().settings;
    assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()), ("/journal/", "YYYY-MM-DD", ""));
}

// ----- settings from the plugin ----------------------------------------------------------

#[test]
fn the_daily_notes_plugins_settings_carry_over() {
    let plugin = "{\n  \"folder\": \"/journal/\",\n  \"format\": \"YYYY-MM-DD\"\n}";
    let mut files = daily_vault();
    files.push((".konijn/plugins/daily-notes/settings.json", plugin));
    let mut shell = Shell::new(&files);
    let s = shell.view().settings;
    assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()), ("/journal/", "YYYY-MM-DD", DAILY_TEMPLATE));
    assert!(s.daily_saved);
    shell.advance(500);
    assert!(shell.store["settings.json"].contains(r#""daily_format": "YYYY-MM-DD""#), "now the core's");
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some("journal/2026-11-23.md"));
    // Once they are the core's, the plugin's aren't read again.
    let path = "/v/.konijn/plugins/daily-notes/settings.json";
    assert_eq!(shell.reads_of(path), 1);
    shell.put(path, r#"{"folder": "elsewhere"}"#);
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert_eq!(shell.reads_of(path), 1);
    assert_eq!(shell.view().settings.daily_folder, "/journal/");

    // Under the app's older names.
    let mut files = daily_vault();
    files.push((".larch/plugins/daily-notes/settings.json", r#"{"template": " Templates/Day.md ", "format": "DD.MM.YYYY"}"#));
    let shell = Shell::new(&files);
    let s = shell.view().settings;
    assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()), (DAILY_FOLDER, "DD.MM.YYYY", "Templates/Day.md"));
    assert_eq!(shell.reads_of("/v/.konijn/plugins/daily-notes/settings.json"), 1, "the newest name first");

    // None anywhere: the defaults, not written, and looked for again next time.
    let mut shell = Shell::new(&daily_vault());
    assert!(!shell.view().settings.daily_saved);
    assert_eq!(shell.reads_of("/v/.safire/plugins/daily-notes/settings.json"), 1);
    shell.advance(500);
    assert!(!shell.store["settings.json"].contains("daily_"));

    // The user's own settings win over the plugin's.
    let mut files = daily_vault();
    files.push((".konijn/plugins/daily-notes/settings.json", plugin));
    let shell = Shell::with(&files, &[("settings.json", r#"{"vault": "/v", "daily_folder": "notes"}"#)]);
    let s = shell.view().settings;
    assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str()), ("notes", DAILY_FORMAT));
    assert_eq!(shell.reads_of("/v/.konijn/plugins/daily-notes/settings.json"), 0);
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
    assert!(!shell.exists(&day_note(T)), "not a day's folder: no day note");
    // A long first line names it in part and opens it whole.
    shell.type_text("- [ ] a block whose first line is far too long to be the name of a page in any sensible vault at all\n\t- [ ] sub\n");
    shell.run_editor("daily.extract-block", 2, 2);
    let name = "a block whose first line is far too long to be the name of a page in any";
    assert_eq!(shell.disk(&format!("Projects/{name}.md")), "- a block whose first line is far too long to be the name of a page in any sensible vault at all\n- [ ] sub\n");
    assert_eq!(*shell.note().text, format!("- [ ] [[{name}]]\n"), "the item keeps its box");
}

#[test]
fn extract_in_a_days_folder_makes_its_day_note_first() {
    let mut shell = Shell::new(&[("templates/Daily Note Template.md", TEMPLATE), ("daily/2026-11-20/Notes.md", "a 😀 b\nrest\n")]);
    shell.open("daily/2026-11-20/Notes.md");
    // UTF-16 offsets: the emoji is two units.
    shell.run_editor("daily.extract-block", 2, 6);
    assert_eq!(shell.disk(&day_note("2026-11-20")), "# 2026-11-20\nFriday 2026-11-20 2026\n");
    assert_eq!(shell.disk("daily/2026-11-20/😀 b.md"), "");
    assert_eq!(shell.disk("daily/2026-11-20/Notes.md"), "a [[😀 b]]\nrest\n");
    let create = shell.ops.iter().position(|o| matches!(o, FsOp::Create { base, .. } if base == "2026-11-20")).unwrap();
    let page = shell.ops.iter().position(|o| matches!(o, FsOp::Create { base, .. } if base == "😀 b")).unwrap();
    assert!(create < page, "the day note first");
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
        ("daily/2026-11-20/2026-11-20.md", "fri"),
        ("daily/2026-11-22/Older.md", "x"),
        ("daily/2026-11-22/Newer.md", "y"),
    ]);
    shell.put("/v/daily/2026-11-22/Newer.md", "y, changed");
    shell.cmd("daily.today");
    assert_eq!(shell.disk(&day_note(T)), "", "no template: empty");
    // Midnight passes.
    shell.date = (2026, 11, 24);
    shell.cmd("daily.today");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-24")));
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // A day folder without its note: its note changed last.
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path().as_deref(), Some("daily/2026-11-22/Newer.md"));
    // From a block, its folder's day.
    shell.cmd("daily.previous");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-20")));
    shell.cmd("daily.next");
    shell.cmd("daily.next");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // Resume Last Block on an empty page: the caret at its start.
    shell.open(&day_note("2026-11-20"));
    shell.cmd("daily.resume-block");
    assert_eq!(shell.note_path(), Some(day_note("2026-11-24")));
    assert_eq!(*shell.note().text, "");
    assert_eq!(shell.note().caret, Some(0));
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
        ("daily/2026-11-20/2026-11-20.md", "fri"),
        ("daily/2026-11-21/a.md", "older"),
        ("daily/2026-11-21/b.md", "newer"),
    ]);
    shell.put("/v/daily/2026-11-21/b.md", "newer, changed");
    shell.cmd("daily.pick");
    let s = shell.view().switcher.unwrap();
    let rows: Vec<(&str, Option<&str>)> = s.rows.iter().map(|r| (r.id.as_str(), r.detail.as_deref())).collect();
    assert_eq!(rows, [(T, Some("Today, new")), ("2026-11-21", Some("2 notes")), ("2026-11-20", None)]);
    assert_eq!(s.selected, Some(0));
    // Daily Note… again closes it.
    shell.cmd("daily.pick");
    assert!(shell.view().switcher.is_none());
    // Typing filters by title, best first.
    shell.send(Event::Switcher(SwitcherInput::Open(SwitcherKind::Days)));
    shell.send(Event::Switcher(SwitcherInput::Query("fri".into())));
    let s = shell.view().switcher.unwrap();
    assert_eq!(s.rows.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["2026-11-20"]);
    shell.send(Event::Switcher(SwitcherInput::Query("notes".into())));
    assert_eq!(shell.view().switcher.unwrap().rows[0].id, "2026-11-21", "or by detail");
    // A day without its note: its latest note.
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("daily/2026-11-21/b.md"));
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
    assert!(rows.iter().all(|r| r.id != "daily.schedule-today"), "not from outside the editor");
    shell.send(Event::Switcher(SwitcherInput::Close));
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    shell.cmd("file.command-palette");
    shell.send(Event::Switcher(SwitcherInput::Query("schedule today".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("daily.schedule-today"));
    // The shell answers with the editor's state; the line becomes a task.
    shell.run_editor("daily.schedule-today", 0, 0);
    assert_eq!(*shell.note().text, format!("- [ ] Hello ⏳ {T}\n"));
    assert_eq!(shell.disk("Welcome.md"), format!("- [ ] Hello ⏳ {T}\n"));
    assert_eq!(shell.view().switcher.as_ref().map(|s| s.kind), None);
    assert_eq!(commands::COMMANDS.iter().filter(|c| c.id.starts_with("daily.")).count(), 9);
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
    shell.put(&format!("{ROOT}/{}", day_note(T)), "- note\n");
    shell.open("Welcome.md");
    shell.url("konijn://daily/resume-block");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    assert_eq!(*shell.note().text, "- note\n");
    assert_eq!(shell.note().caret, Some(6));
    shell.url("konijn://daily/today?day=2001-02-03");
    assert_eq!(shell.note_path(), Some(day_note("2001-02-03")));
    shell.url("konijn://daily/today");
    assert_eq!(shell.note_path(), Some(day_note(T)));
    // An unknown action does nothing.
    let ops = shell.ops.len();
    shell.url("konijn://daily/yesterday");
    assert_eq!(shell.ops.len(), ops);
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
