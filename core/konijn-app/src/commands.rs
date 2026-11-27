//! The command registry: everything a user can run from the palette, find
//! in a menu or bind to a key, under a stable id (`file.new-note`,
//! `go.back`). Swift `Commands.swift` + `AppCommands.swift`; spec-app.md §5.
//!
//! Commands the core owns run on `Event::Command(id)`. The others are the
//! shell's (text editing, clipboard, AppKit's window and app actions): the
//! core lists them for menus, the palette and the key table, and when the
//! palette picks one it asks the shell to run it (`ViewModel::run_request`).
//! Daily notes' (`daily.*`) were the Daily Notes plugin's; they keep its
//! names, keys and menu places (the end of the File, Edit, Format and Go
//! menus).
//!
//! Agents: Ask Agent… (`agent.ask`, ⌘J), Run Skill… (`agent.run-skill`)
//! and New Skill… (`agent.new-skill`), at the end of the Go menu (three
//! items aren't worth a menu of their own), open the prompt, the skills
//! of the active note's folder and a new skill's name; every skill the active
//! note's folder has is a command of its own, `agent.skill:<name>`, listed
//! in the palette as "Skill: <name>" ([`crate::agents`]). ⌘J was Jump to
//! Selection's, which keeps its menu item without a default key.

use std::collections::BTreeMap;
use std::sync::Arc;

use crate::index::fuzzy_score;
use crate::keys::{self, CommandKeys, KeyTable};
use crate::model::Model;
use crate::paths;
use crate::settings::{self, SettingsEdit};
use crate::{Out, agents, daily, files, notes, sidebar, switcher, windows};

/// Who carries a command out.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Owner {
    Core,
    /// The shell's own action (the text view's, AppKit's).
    Shell,
}

/// Where a command sits in the menu bar.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct MenuPlace {
    /// App, File, Edit, Format, View, Go, Window, Help.
    pub menu: &'static str,
    /// Items of one group sit together; a separator goes between groups.
    pub group: &'static str,
    /// A submenu of `menu` (Edit ▸ Find).
    pub submenu: Option<&'static str>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommandSpec {
    /// Stable: keymap.json and agents name commands by it.
    pub id: &'static str,
    pub name: &'static str,
    /// The palette's prefix and the Keyboard page's group.
    pub category: &'static str,
    pub defaults: &'static [&'static str],
    /// Where its shortcuts apply (`None`: everywhere): `Editor`, `Editor || FindBar`.
    pub context: Option<&'static str>,
    /// Listed in the palette (not "quiet").
    pub palette: bool,
    pub owner: Owner,
    pub menu: Option<MenuPlace>,
}

impl CommandSpec {
    /// "File: New Note", as the palette lists it.
    pub fn title(&self) -> String {
        format!("{}: {}", self.category, self.name)
    }
}

const ED: Option<&str> = Some("Editor");
const FIND: Option<&str> = Some("Editor || FindBar");

const fn m(menu: &'static str, group: &'static str) -> Option<MenuPlace> {
    Some(MenuPlace { menu, group, submenu: None })
}

const fn sub(menu: &'static str, group: &'static str, submenu: &'static str) -> Option<MenuPlace> {
    Some(MenuPlace { menu, group, submenu: Some(submenu) })
}

const fn core(id: &'static str, name: &'static str, category: &'static str, defaults: &'static [&'static str], menu: Option<MenuPlace>) -> CommandSpec {
    CommandSpec { id, name, category, defaults, context: None, palette: true, owner: Owner::Core, menu }
}

const fn shell(
    id: &'static str,
    name: &'static str,
    category: &'static str,
    defaults: &'static [&'static str],
    context: Option<&'static str>,
    menu: Option<MenuPlace>,
) -> CommandSpec {
    CommandSpec { id, name, category, defaults, context, palette: true, owner: Owner::Shell, menu }
}

/// A core command on the editor's selection (`EditorInput::Run`).
const fn in_editor(mut c: CommandSpec) -> CommandSpec {
    c.context = ED;
    c
}

/// The category daily notes' commands are listed under.
const DAILY: &str = "Daily Notes";
/// Ask Agent… and the skills.
pub const AGENTS: &str = "Agents";
/// Blocks: folding, focus, moving.
const OUTLINE: &str = "Outline";

const fn quiet(mut c: CommandSpec) -> CommandSpec {
    c.palette = false;
    c
}

const fn text(id: &'static str, name: &'static str, defaults: &'static [&'static str]) -> CommandSpec {
    quiet(shell(id, name, "Text", defaults, ED, None))
}

/// Every built-in command, in registry order (the palette's order for ties).
pub static COMMANDS: &[CommandSpec] = &[
    shell("app.about", "About Konijn", "App", &[], None, m("App", "about")),
    shell("app.settings", "Settings…", "App", &["cmd-,"], None, m("App", "settings")),
    shell("app.hide", "Hide Konijn", "App", &["cmd-h"], None, m("App", "hide")),
    shell("app.hide-others", "Hide Others", "App", &["alt-cmd-h"], None, m("App", "hide")),
    shell("app.show-all", "Show All", "App", &[], None, m("App", "hide")),
    shell("app.quit", "Quit Konijn", "App", &["cmd-q"], None, m("App", "quit")),
    core("file.new-note", "New Note", "File", &["cmd-n"], m("File", "new")),
    core("file.new-folder", "New Folder", "File", &["cmd-shift-n"], m("File", "new")),
    core("file.new-tab", "New Tab", "File", &["cmd-t"], m("File", "new")),
    core("file.open-note", "Open Note…", "File", &["cmd-o"], m("File", "open")),
    core("file.command-palette", "Command Palette…", "File", &["cmd-p", "cmd-shift-p"], m("File", "open")),
    shell("file.open-folder", "Open Folder…", "File", &["cmd-shift-o"], None, m("File", "open")),
    core("file.close-tab", "Close Tab", "File", &["cmd-w"], m("File", "close")),
    core("file.close-window", "Close Window", "File", &["cmd-shift-w"], m("File", "close")),
    core("file.save", "Save", "File", &["cmd-s"], m("File", "close")),
    core("file.rename", "Rename…", "File", &["f2"], m("File", "note")),
    core("file.reveal-in-finder", "Reveal in Finder", "File", &[], m("File", "note")),
    core("file.reveal-in-sidebar", "Reveal in Sidebar", "File", &["alt-cmd-j"], m("File", "note")),
    core("file.add-to-panes", "Add to Panes", "File", &[], m("File", "note")),
    core("file.move-to-trash", "Move to Trash", "File", &[], m("File", "note")),
    core("daily.new-block", "New Block", DAILY, &["cmd-shift-m"], m("File", "daily")),
    shell("edit.undo", "Undo", "Edit", &["cmd-z"], ED, m("Edit", "undo")),
    shell("edit.redo", "Redo", "Edit", &["cmd-shift-z"], ED, m("Edit", "undo")),
    shell("edit.cut", "Cut", "Edit", &["cmd-x"], ED, m("Edit", "clipboard")),
    shell("edit.copy", "Copy", "Edit", &["cmd-c"], ED, m("Edit", "clipboard")),
    shell("edit.paste", "Paste", "Edit", &["cmd-v"], ED, m("Edit", "clipboard")),
    shell("edit.paste-plain", "Paste and Match Style", "Edit", &["alt-cmd-shift-v"], ED, m("Edit", "clipboard")),
    shell("edit.delete", "Delete", "Edit", &[], ED, m("Edit", "clipboard")),
    shell("edit.select-all", "Select All", "Edit", &["cmd-a"], ED, m("Edit", "clipboard")),
    core("file.find-in-notes", "Find in Notes…", "Edit", &["cmd-shift-f"], sub("Edit", "find", "Find")),
    shell("edit.find", "Find…", "Edit", &["cmd-f"], FIND, sub("Edit", "find", "Find")),
    shell("edit.find-replace", "Find and Replace…", "Edit", &["alt-cmd-f"], FIND, sub("Edit", "find", "Find")),
    shell("edit.find-next", "Find Next", "Edit", &["cmd-g"], FIND, sub("Edit", "find", "Find")),
    shell("edit.find-previous", "Find Previous", "Edit", &["cmd-shift-g"], FIND, sub("Edit", "find", "Find")),
    shell("edit.use-selection-for-find", "Use Selection for Find", "Edit", &["cmd-e"], ED, sub("Edit", "find", "Find")),
    shell("edit.jump-to-selection", "Jump to Selection", "Edit", &[], ED, sub("Edit", "find", "Find")),
    shell("edit.upper-case", "Make Upper Case", "Edit", &[], ED, sub("Edit", "find", "Transformations")),
    shell("edit.lower-case", "Make Lower Case", "Edit", &[], ED, sub("Edit", "find", "Transformations")),
    shell("edit.capitalize", "Capitalize", "Edit", &[], ED, sub("Edit", "find", "Transformations")),
    shell("edit.start-speaking", "Start Speaking", "Edit", &[], ED, sub("Edit", "find", "Speech")),
    shell("edit.stop-speaking", "Stop Speaking", "Edit", &[], None, sub("Edit", "find", "Speech")),
    shell("edit.move-line-up", "Move Line Up", "Edit", &["alt-up"], ED, m("Edit", "lines")),
    shell("edit.move-line-down", "Move Line Down", "Edit", &["alt-down"], ED, m("Edit", "lines")),
    shell("outline.move-up", "Move Block Up", "Edit", &["alt-cmd-up"], ED, m("Edit", "lines")),
    shell("outline.move-down", "Move Block Down", "Edit", &["alt-cmd-down"], ED, m("Edit", "lines")),
    shell("edit.duplicate-line", "Duplicate Line", "Edit", &["cmd-shift-d"], ED, m("Edit", "lines")),
    shell("edit.delete-line", "Delete Line", "Edit", &["cmd-shift-k"], ED, m("Edit", "lines")),
    // AppKit adds Emoji & Symbols to the Edit menu itself.
    shell("edit.emoji", "Emoji & Symbols", "Edit", &["ctrl-cmd-space"], ED, None),
    in_editor(core("outline.copy-link", "Copy Block Link", "Edit", &["alt-cmd-c"], m("Edit", "daily"))),
    in_editor(core("daily.extract-block", "Extract to Page", DAILY, &["alt-cmd-x"], m("Edit", "daily"))),
    shell("format.bold", "Bold", "Format", &["cmd-b"], ED, m("Format", "inline")),
    shell("format.italic", "Italic", "Format", &["cmd-i"], ED, m("Format", "inline")),
    shell("format.strikethrough", "Strikethrough", "Format", &["cmd-shift-x"], ED, m("Format", "inline")),
    shell("format.highlight", "Highlight", "Format", &["cmd-shift-h"], ED, m("Format", "inline")),
    shell("format.code", "Inline Code", "Format", &["cmd-shift-c"], ED, m("Format", "inline")),
    shell("format.link", "Link", "Format", &["cmd-k"], ED, m("Format", "inline")),
    shell("format.toggle-task", "Toggle Checklist", "Format", &["cmd-l", "cmd-enter"], ED, m("Format", "blocks")),
    shell("format.list", "Bulleted List", "Format", &[], ED, m("Format", "blocks")),
    shell("format.insert-table", "Insert Table", "Format", &[], ED, m("Format", "blocks")),
    shell("outline.convert", "Convert to Outline", "Format", &[], ED, m("Format", "blocks")),
    shell("format.body", "Body Text", "Format", &[], ED, m("Format", "headings")),
    shell("format.heading-1", "Heading 1", "Format", &["cmd-1"], ED, m("Format", "headings")),
    shell("format.heading-2", "Heading 2", "Format", &["cmd-2"], ED, m("Format", "headings")),
    shell("format.heading-3", "Heading 3", "Format", &["cmd-3"], ED, m("Format", "headings")),
    shell("format.heading-4", "Heading 4", "Format", &["cmd-4"], ED, m("Format", "headings")),
    shell("format.heading-5", "Heading 5", "Format", &["cmd-5"], ED, m("Format", "headings")),
    shell("format.heading-6", "Heading 6", "Format", &["cmd-6"], ED, m("Format", "headings")),
    in_editor(core("daily.schedule-today", "Schedule Today", DAILY, &[], m("Format", "schedule"))),
    in_editor(core("daily.push-day", "Push One Day", DAILY, &[], m("Format", "schedule"))),
    shell("table.add-row", "Add Row Below", "Table", &[], ED, None),
    shell("table.delete-row", "Delete Row", "Table", &[], ED, None),
    shell("table.add-column", "Add Column After", "Table", &[], ED, None),
    shell("table.delete-column", "Delete Column", "Table", &[], ED, None),
    core("view.sidebar", "Toggle Sidebar", "View", &["cmd-\\", "ctrl-cmd-s"], m("View", "panels")),
    core("view.reading", "Reading View", "View", &["cmd-shift-e"], m("View", "panels")),
    shell("outline.fold", "Fold", OUTLINE, &["ctrl-cmd-left"], ED, m("View", "outline")),
    shell("outline.unfold", "Unfold", OUTLINE, &["ctrl-cmd-right"], ED, m("View", "outline")),
    shell("outline.fold-all", "Fold All", OUTLINE, &[], ED, m("View", "outline")),
    shell("outline.unfold-all", "Unfold All", OUTLINE, &[], ED, m("View", "outline")),
    shell("outline.focus", "Focus In", OUTLINE, &["ctrl-cmd-down"], ED, m("View", "outline")),
    shell("outline.unfocus", "Focus Out", OUTLINE, &["ctrl-cmd-up"], ED, m("View", "outline")),
    core("view.actual-size", "Actual Size", "View", &["cmd-0"], m("View", "zoom")),
    core("view.zoom-in", "Zoom In", "View", &["cmd-+", "cmd-="], m("View", "zoom")),
    core("view.zoom-out", "Zoom Out", "View", &["cmd--"], m("View", "zoom")),
    // AppKit adds Enter Full Screen to the View menu itself.
    shell("view.full-screen", "Enter Full Screen", "View", &["ctrl-cmd-f"], None, None),
    core("go.back", "Back", "Go", &["cmd-["], m("Go", "history")),
    core("go.forward", "Forward", "Go", &["cmd-]"], m("Go", "history")),
    core("daily.today", "Today’s Note", DAILY, &["cmd-shift-enter"], m("Go", "daily")),
    core("daily.previous", "Previous Daily Note", DAILY, &["alt-cmd-left"], m("Go", "daily")),
    core("daily.next", "Next Daily Note", DAILY, &["alt-cmd-right"], m("Go", "daily")),
    core("daily.pick", "Daily Note…", DAILY, &[], m("Go", "daily")),
    core("daily.resume-block", "Resume Last Block", DAILY, &["cmd-shift-j"], m("Go", "blocks")),
    shell("outline.previous-block", "Previous Block", OUTLINE, &[], ED, m("Go", "blocks")),
    shell("outline.next-block", "Next Block", OUTLINE, &[], ED, m("Go", "blocks")),
    core("agent.ask", "Ask Agent…", AGENTS, &["cmd-j"], m("Go", "agents")),
    core("agent.run-skill", "Run Skill…", AGENTS, &[], m("Go", "agents")),
    core("agent.new-skill", "New Skill…", AGENTS, &[], m("Go", "agents")),
    shell("window.minimize", "Minimize", "Window", &["cmd-m"], None, m("Window", "window")),
    shell("window.zoom", "Zoom", "Window", &[], None, m("Window", "window")),
    core("window.previous-tab", "Show Previous Tab", "Window", &["cmd-shift-[", "ctrl-shift-tab"], m("Window", "tabs")),
    core("window.next-tab", "Show Next Tab", "Window", &["cmd-shift-]", "ctrl-tab"], m("Window", "tabs")),
    quiet(core("window.tab-1", "Show Tab 1", "Window", &["alt-cmd-1"], None)),
    quiet(core("window.tab-2", "Show Tab 2", "Window", &["alt-cmd-2"], None)),
    quiet(core("window.tab-3", "Show Tab 3", "Window", &["alt-cmd-3"], None)),
    quiet(core("window.tab-4", "Show Tab 4", "Window", &["alt-cmd-4"], None)),
    quiet(core("window.tab-5", "Show Tab 5", "Window", &["alt-cmd-5"], None)),
    quiet(core("window.tab-6", "Show Tab 6", "Window", &["alt-cmd-6"], None)),
    quiet(core("window.tab-7", "Show Tab 7", "Window", &["alt-cmd-7"], None)),
    quiet(core("window.tab-8", "Show Tab 8", "Window", &["alt-cmd-8"], None)),
    quiet(core("window.tab-9", "Show Last Tab", "Window", &["alt-cmd-9"], None)),
    shell("window.bring-all-to-front", "Bring All to Front", "Window", &[], None, m("Window", "arrange")),
    shell("help.konijn-help", "Konijn Help", "Help", &[], None, m("Help", "help")),
    text("text.move-left", "Move Left", &["left", "ctrl-b"]),
    text("text.move-right", "Move Right", &["right", "ctrl-f"]),
    text("text.move-up", "Move Up", &["up", "ctrl-p"]),
    text("text.move-down", "Move Down", &["down", "ctrl-n"]),
    text("text.move-word-left", "Move Word Left", &["alt-left"]),
    text("text.move-word-right", "Move Word Right", &["alt-right"]),
    text("text.move-line-start", "Move to Line Start", &["cmd-left", "home", "ctrl-a"]),
    text("text.move-line-end", "Move to Line End", &["cmd-right", "end", "ctrl-e"]),
    text("text.move-doc-start", "Move to Start", &["cmd-up"]),
    text("text.move-doc-end", "Move to End", &["cmd-down"]),
    text("text.page-up", "Page Up", &["pageup"]),
    text("text.page-down", "Page Down", &["pagedown"]),
    text("text.select-left", "Select Left", &["shift-left"]),
    text("text.select-right", "Select Right", &["shift-right"]),
    text("text.select-up", "Select Up", &["shift-up"]),
    text("text.select-down", "Select Down", &["shift-down"]),
    text("text.select-word-left", "Select Word Left", &["alt-shift-left"]),
    text("text.select-word-right", "Select Word Right", &["alt-shift-right"]),
    text("text.select-line-start", "Select to Line Start", &["cmd-shift-left", "shift-home"]),
    text("text.select-line-end", "Select to Line End", &["cmd-shift-right", "shift-end"]),
    text("text.select-doc-start", "Select to Start", &["cmd-shift-up"]),
    text("text.select-doc-end", "Select to End", &["cmd-shift-down"]),
    text("text.select-page-up", "Select Page Up", &["shift-pageup"]),
    text("text.select-page-down", "Select Page Down", &["shift-pagedown"]),
    text("text.delete-backward", "Delete Backward", &["backspace", "shift-backspace", "ctrl-h"]),
    text("text.delete-forward", "Delete Forward", &["delete", "ctrl-d"]),
    text("text.delete-word-left", "Delete Word Backward", &["alt-backspace"]),
    text("text.delete-word-right", "Delete Word Forward", &["alt-delete"]),
    text("text.delete-to-line-start", "Delete to Line Start", &["cmd-backspace"]),
    text("text.delete-to-line-end", "Delete to Line End", &["cmd-delete", "ctrl-k"]),
    text("text.newline", "New Line", &["enter"]),
    text("text.soft-newline", "Line Break", &["shift-enter"]),
    text("text.indent", "Indent", &["tab"]),
    text("text.outdent", "Outdent", &["shift-tab"]),
    text("text.cancel", "Cancel", &["escape"]),
];

pub fn spec(id: &str) -> Option<&'static CommandSpec> {
    COMMANDS.iter().find(|c| c.id == id)
}

// ----- where the keyboard is ---------------------------------------------------------

/// What has the keyboard, as the shell reports it: what Editor-context
/// commands (and the palette's list) depend on.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum FocusArea {
    /// The note's text.
    Editor,
    /// The editor's find bar.
    FindBar,
    Sidebar,
    /// The note's name in the title bar.
    Title,
    Switcher,
    #[default]
    Other,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Focus {
    pub area: FocusArea,
    /// The caret is in a Markdown table (Table commands).
    pub in_table: bool,
}

impl Focus {
    /// The key contexts the shell dispatches keys in (`KeyTable::command_for`).
    pub fn contexts(&self) -> Vec<&'static str> {
        let mut out = vec!["Workspace"];
        match self.area {
            FocusArea::Editor => out.push("Editor"),
            FocusArea::FindBar => out.push("FindBar"),
            _ => {}
        }
        out
    }
}

// ----- the key table ------------------------------------------------------------------

/// Resolves the shortcuts: Konijn's defaults under the user's keymap.json.
pub fn rebuild_keys(model: &mut Model) {
    let commands: Vec<(CommandKeys, bool)> = COMMANDS
        .iter()
        .map(|c| {
            (
                CommandKeys {
                    id: c.id.to_string(),
                    defaults: c.defaults.iter().map(|k| k.to_string()).collect(),
                    context: c.context.map(str::to_string),
                },
                c.menu.is_some(),
            )
        })
        .collect();
    let version = model.keys.version + 1;
    model.keys = Arc::new(KeyTable::build(&commands, &model.keymap_user, version));
}

/// Settings ▸ Keyboard.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum KeysEdit {
    /// A command's shortcuts (normalized; unparsable ones dropped); `None`
    /// goes back to its defaults, an empty list means none.
    Set { command: String, keys: Option<Vec<String>> },
    /// Every command back to its defaults.
    ResetAll,
}

pub fn edit_keys(model: &mut Model, edit: KeysEdit, out: &mut Out) {
    let before: BTreeMap<String, Vec<String>> = model.keymap_user.clone();
    match edit {
        KeysEdit::Set { command, keys: Some(list) } => {
            let list: Vec<String> = list.iter().filter_map(|k| keys::normalize(k)).collect();
            model.keymap_user.insert(command, list);
        }
        KeysEdit::Set { command, keys: None } => {
            model.keymap_user.remove(&command);
        }
        KeysEdit::ResetAll => model.keymap_user.clear(),
    }
    if model.keymap_user != before {
        rebuild_keys(model);
        settings::mark(model, crate::capabilities::StoreFile::Keymap, out);
    }
}

// ----- state of commands --------------------------------------------------------------

/// Whether `c` can run now, with the keyboard at `focus`.
pub fn enabled(model: &Model, c: &CommandSpec, focus: Focus) -> bool {
    if model.shell.lacks(c.id) {
        return false;
    }
    let note = windows::active_note(model).is_some();
    let vault = model.vault.is_some();
    // The active window's tabs (its native window's group).
    let windows = windows::tabs(model).len();
    let active = model.active;
    match c.id {
        "go.back" => active.is_some_and(|w| windows::can_step(model, w, -1)),
        "go.forward" => active.is_some_and(|w| windows::can_step(model, w, 1)),
        "window.next-tab" | "window.previous-tab" => windows > 1,
        id if id.starts_with("window.tab-") => {
            let n: usize = id["window.tab-".len()..].parse().unwrap_or(0);
            windows > 1 && (n == 9 || n <= windows)
        }
        "view.reading" | "file.rename" | "file.reveal-in-finder" | "file.reveal-in-sidebar" | "file.add-to-panes" | "file.move-to-trash" | "file.save" => note,
        "file.new-note" | "file.new-folder" | "file.open-note" | "file.find-in-notes" | "file.new-tab" => vault,
        "daily.today" | "daily.previous" | "daily.next" | "daily.pick" | "daily.new-block" | "daily.resume-block" => vault,
        "agent.ask" | "agent.run-skill" | "agent.new-skill" => vault && model.shell.agents,
        "daily.previous-block" | "daily.next-block" => note,
        id if id.starts_with("table.") => note && focus.area == FocusArea::Editor && focus.in_table,
        _ => match c.context {
            Some("Editor") => note && focus.area == FocusArea::Editor,
            Some("Editor || FindBar") => note && matches!(focus.area, FocusArea::Editor | FocusArea::FindBar),
            _ => true,
        },
    }
}

pub fn checked(model: &Model, id: &str) -> bool {
    match id {
        "view.reading" => windows::active_window(model).is_some_and(|w| w.reading && w.note.is_some()),
        _ => false,
    }
}

/// The menu item's title (Toggle Sidebar says what it will do).
pub fn menu_title(model: &Model, c: &CommandSpec) -> &'static str {
    match c.id {
        "view.sidebar" if model.state.sidebar_visible => "Hide Sidebar",
        "view.sidebar" => "Show Sidebar",
        _ => c.name,
    }
}

// ----- running ------------------------------------------------------------------------

/// Where a run came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    Palette,
    Menu,
    Hotkey,
    Api,
}

/// Runs a core command by id; records it among the recent ones. Returns
/// false for unknown, disabled and the shell's commands.
pub fn run(model: &mut Model, id: &str, source: Source, out: &mut Out) -> bool {
    if let Some(skill) = agents::skill_command(id) {
        if model.vault.is_none() || !model.shell.agents {
            return false;
        }
        note_recent(model, id);
        agents::start(model, None, Some(skill.to_string()), None, None, out);
        return true;
    }
    let Some(c) = spec(id) else { return false };
    let _ = source;
    note_recent(model, id);
    if c.owner == Owner::Shell {
        return false;
    }
    if !enabled(model, c, model.focus) {
        return false;
    }
    let window = model.active;
    let path = windows::active_path(model);
    match id {
        "file.new-note" => files::new_note(model, None),
        "file.new-folder" => files::new_folder(model, None),
        "file.new-tab" => windows::new_tab(model, out),
        "file.open-note" => switcher::toggle_search(model, false, out),
        "file.find-in-notes" => switcher::toggle_search(model, true, out),
        "file.command-palette" => switcher::toggle(model, switcher::SwitcherKind::Commands),
        "file.close-tab" => match window {
            Some(w) => windows::close(model, w, out),
            None => crate::model::quit(model, out),
        },
        "file.close-window" => windows::close_window(model, out),
        "file.save" => {
            if let Some(note) = windows::active_note(model) {
                if let Some(n) = notes::find_mut(model, note)
                    && n.dirty()
                {
                    n.want_save = true;
                }
                notes::kick(model, note, out);
            }
        }
        "file.rename" => {
            if let Some(w) = window.and_then(|w| windows::get_mut(model, w)) {
                w.rename_requests += 1;
            }
        }
        "file.reveal-in-finder" => {
            if let (Some(p), Some(v)) = (path, model.vault.as_ref()) {
                out.platform(crate::capabilities::PlatformOp::Reveal(paths::join(&v.root, &p)));
            }
        }
        "file.reveal-in-sidebar" => {
            if let Some(p) = path {
                sidebar::set_visible(model, true, out);
                sidebar::reveal(model, &p);
                model.sidebar.focus_requests += 1;
            }
        }
        "file.add-to-panes" => {
            if let (Some(w), Some(p)) = (window, path) {
                crate::panes::add_note(model, w, &p, out);
            }
        }
        "file.move-to-trash" => {
            if let Some(p) = path {
                files::trash(model, &p);
            }
        }
        "view.sidebar" => {
            let visible = !model.state.sidebar_visible;
            sidebar::set_visible(model, visible, out);
        }
        "view.reading" => {
            if let Some(w) = window.and_then(|w| windows::get_mut(model, w)) {
                w.reading = !w.reading;
            }
        }
        "view.actual-size" => settings::edit(model, SettingsEdit::TextScale(1.0), out),
        "view.zoom-in" => settings::zoom(model, true, out),
        "view.zoom-out" => settings::zoom(model, false, out),
        "go.back" | "go.forward" => {
            if let Some(w) = window {
                windows::step(model, w, if id == "go.back" { -1 } else { 1 }, out);
            }
        }
        "window.next-tab" => windows::cycle(model, 1, out),
        "window.previous-tab" => windows::cycle(model, -1, out),
        id if id.starts_with("window.tab-") => {
            let n = id["window.tab-".len()..].parse().unwrap_or(0);
            windows::select_number(model, n, out);
        }
        id if id.starts_with("daily.") || id == "outline.copy-link" => daily::command(model, id),
        "agent.ask" => switcher::toggle(model, switcher::SwitcherKind::Prompt),
        "agent.run-skill" => switcher::toggle(model, switcher::SwitcherKind::Skills),
        "agent.new-skill" => switcher::toggle(model, switcher::SwitcherKind::NewSkill),
        _ => return false,
    }
    true
}

/// Recently run commands, most recent first (eight, in memory).
pub fn note_recent(model: &mut Model, id: &str) {
    model.recent.retain(|r| r != id);
    model.recent.insert(0, id.to_string());
    model.recent.truncate(8);
}

/// The palette's order: with no query, recently run commands first, then
/// as listed; with one, the best fuzzy match of the name (+10) or of
/// "Category: Name", recent ones a little ahead.
pub fn rank<T>(
    items: Vec<T>,
    query: &str,
    recent: &[String],
    id: impl Fn(&T) -> &str,
    name: impl Fn(&T) -> &str,
    title: impl Fn(&T) -> String,
) -> Vec<T> {
    let mut scored: Vec<(i64, usize, T)> = Vec::new();
    for (order, item) in items.into_iter().enumerate() {
        let boost = recent.iter().position(|r| r == id(&item)).map(|i| 1000 - 10 * i as i64).unwrap_or(0);
        if query.is_empty() {
            scored.push((boost, order, item));
        } else if let Some(s) = fuzzy_score(query, name(&item)).map(|s| s + 10).into_iter().chain(fuzzy_score(query, &title(&item))).max() {
            scored.push((s + boost / 20, order, item));
        }
    }
    scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    scored.into_iter().map(|s| s.2).collect()
}

/// What the palette offers, judged from where the keyboard was when it
/// opened; it doesn't offer itself.
pub fn palette(model: &Model, origin: Focus, query: &str) -> Vec<&'static CommandSpec> {
    rank(palette_commands(model, origin), query, &model.recent, |c| c.id, |c| c.name, |c| c.title())
}

/// The commands the palette offers, in registry order.
pub fn palette_commands(model: &Model, origin: Focus) -> Vec<&'static CommandSpec> {
    COMMANDS.iter().filter(|c| c.palette && c.id != "file.command-palette" && enabled(model, c, origin)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_are_unique_and_keys_parse() {
        let mut ids: Vec<&str> = COMMANDS.iter().map(|c| c.id).collect();
        ids.sort();
        let n = ids.len();
        ids.dedup();
        assert_eq!(ids.len(), n);
        for c in COMMANDS {
            for k in c.defaults {
                assert!(keys::normalize(k).is_some(), "{} {k}", c.id);
            }
        }
        assert_eq!(spec("format.toggle-task").unwrap().defaults, ["cmd-l", "cmd-enter"]);
    }

    #[test]
    fn no_two_defaults_share_a_key_where_both_apply() {
        let mut seen: Vec<(String, &CommandSpec)> = Vec::new();
        for c in COMMANDS {
            for k in c.defaults {
                let k = keys::normalize(k).unwrap();
                if let Some((_, other)) = seen.iter().find(|(x, o)| *x == k && keys::overlap(o.context, c.context)) {
                    panic!("{} and {} both take {k}", other.id, c.id);
                }
                seen.push((k, c));
            }
        }
    }

    #[test]
    fn palette_ranking_puts_recent_and_better_matches_first() {
        let shared = ["file.new-note", "file.new-folder", "file.open-note", "file.command-palette", "file.rename", "file.move-to-trash", "edit.find", "go.back", "go.forward"];
        let items: Vec<&CommandSpec> = shared.iter().filter_map(|id| spec(id)).collect();
        let none = rank(items.clone(), "", &["go.back".into()], |c| c.id, |c| c.name, |c| c.title());
        assert_eq!(none[0].id, "go.back");
        let q = rank(items, "new f", &[], |c| c.id, |c| c.name, |c| c.title());
        assert_eq!(q[0].id, "file.new-folder");
    }
}
