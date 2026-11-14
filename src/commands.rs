//! The command registry: everything a user can run from the palette, find in
//! a menu or bind to a key, under a stable id (`format.bold`, `go.back`,
//! `daily-notes.today`). Built-in commands wrap Safire's GPUI actions;
//! plugin commands run through [`RunCommand`].
//!
//! Shortcuts come in three layers, weakest first: Safire's defaults, plugin
//! defaults, and the user's own choices (Settings ▸ Keyboard, saved in
//! `keymap.json`). A shortcut taken by a stronger layer is removed from the
//! weaker ones wherever both would apply, so a key always does one thing.
//! Plugins never take the standard macOS shortcuts (⌘C, ⌘Q, …) by default;
//! only the user can reassign those.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::rc::Rc;

use gpui::{Action, App, BorrowAppContext as _, Global, KeyBinding, KeyBindingContextPredicate, Keystroke, SharedString};

use crate::editor as e;
use crate::planner as p;
use crate::workspace as w;

/// Where a command was started from (plugins can tell).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Source {
    Palette,
    Menu,
    #[default]
    Hotkey,
    Api,
}

impl Source {
    pub fn as_str(self) -> &'static str {
        match self {
            Source::Palette => "palette",
            Source::Menu => "menu",
            Source::Hotkey => "hotkey",
            Source::Api => "api",
        }
    }
}

/// Runs a plugin command. Two of them are equal when they name the same
/// command, so the menu bar finds a command's shortcut in the keymap while
/// its items still report that they were chosen from the menu.
#[derive(Clone, Debug, gpui::Action)]
#[action(namespace = safire, no_json)]
pub struct RunCommand {
    pub id: SharedString,
    pub source: Source,
}

impl PartialEq for RunCommand {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Owner {
    Builtin,
    /// A plugin's id.
    Plugin(SharedString),
}

/// Where a plugin command is available (and its shortcut active).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum When {
    #[default]
    Always,
    Vault,
    Note,
    Editor,
    Planner,
}

impl When {
    pub fn parse(s: &str) -> When {
        match s {
            "vault" => When::Vault,
            "note" => When::Note,
            "editor" => When::Editor,
            "planner" => When::Planner,
            _ => When::Always,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            When::Always => "always",
            When::Vault => "vault",
            When::Note => "note",
            When::Editor => "editor",
            When::Planner => "planner",
        }
    }

    /// The key context its shortcuts are bound in. Commands available
    /// anywhere in the main window bind in `Workspace`, below text fields, so
    /// a field keeps its own editing keys.
    fn context(self) -> &'static str {
        match self {
            When::Editor => "Editor",
            When::Planner => "PlannerList",
            _ => "Workspace",
        }
    }
}

/// A plugin command's place in the menu bar.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MenuPlacement {
    pub menu: SharedString,
    pub group: Option<SharedString>,
}

pub struct Command {
    pub id: SharedString,
    pub name: SharedString,
    /// The palette prefix and the Keyboard page's group: "File", "Text", a
    /// plugin's name.
    pub category: SharedString,
    pub action: Box<dyn Action>,
    pub defaults: Vec<SharedString>,
    /// The key context its shortcuts apply in (`None`: everywhere).
    pub context: Option<SharedString>,
    pub owner: Owner,
    /// Listed in the command palette.
    pub palette: bool,
    // -- Plugin commands --
    pub when: When,
    pub menus: Vec<MenuPlacement>,
    pub enabled: bool,
    pub checked: bool,
}

impl Command {
    fn builtin(id: &str, name: &str, category: &str, action: impl Action, keys: &[&str], context: Option<&str>) -> Self {
        Self {
            id: id.to_string().into(),
            name: name.to_string().into(),
            category: category.to_string().into(),
            action: Box::new(action),
            defaults: keys.iter().map(|k| SharedString::from(k.to_string())).collect(),
            context: context.map(|c| SharedString::from(c.to_string())),
            owner: Owner::Builtin,
            palette: true,
            when: When::Always,
            menus: Vec::new(),
            enabled: true,
            checked: false,
        }
    }

    fn quiet(mut self) -> Self {
        self.palette = false;
        self
    }

    /// "Format: Bold", as the palette lists it.
    pub fn title(&self) -> String {
        format!("{}: {}", self.category, self.name)
    }

    pub fn is_plugin(&self) -> bool {
        matches!(self.owner, Owner::Plugin(_))
    }
}

/// A plugin command as the plugin declares it.
pub struct PluginCommand {
    pub plugin: SharedString,
    pub plugin_name: SharedString,
    /// The full id, `<plugin>.<id>`.
    pub id: SharedString,
    pub name: SharedString,
    pub hotkeys: Vec<SharedString>,
    pub when: When,
    pub menus: Vec<MenuPlacement>,
    pub hidden: bool,
}

/// The layer a shortcut comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Layer {
    Builtin,
    Plugin,
    User,
}

/// One shortcut of one command, after resolving the layers.
#[derive(Clone, Debug)]
pub struct Binding {
    pub command: SharedString,
    /// Normalised, e.g. `shift-cmd-left`.
    pub keys: SharedString,
    pub layer: Layer,
    /// The command whose shortcut this displaced (weaker) or that displaced
    /// it (when `active` is false).
    pub conflict: Option<SharedString>,
    pub active: bool,
}

/// The standard macOS shortcuts plugins can't take by default.
const PROTECTED: &[&str] = &[
    "cmd-q", "cmd-w", "cmd-h", "alt-cmd-h", "cmd-m", "cmd-,", "cmd-z", "shift-cmd-z", "cmd-x", "cmd-c", "cmd-v",
    "cmd-a", "cmd-s", "cmd-p", "cmd-o", "cmd-n", "cmd-f",
];

#[derive(Default)]
pub struct Registry {
    commands: Vec<Command>,
    /// The user's shortcuts: command id → keys (empty: none).
    user: BTreeMap<String, Vec<String>>,
    /// Bindings not managed here: text fields, lists, the switcher's arrows.
    base: Vec<KeyBinding>,
    /// The resolved shortcuts of every command, in layer order.
    bindings: Vec<Binding>,
    /// Bumped on every change, so views can tell.
    pub version: usize,
}

impl Global for Registry {}

fn keymap_path() -> Option<PathBuf> {
    dirs::data_dir().map(|d| d.join("Safire").join("keymap.json"))
}

fn load_user_keymap() -> BTreeMap<String, Vec<String>> {
    keymap_path()
        .and_then(|p| std::fs::read_to_string(p).ok())
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_user_keymap(map: &BTreeMap<String, Vec<String>>) {
    if crate::settings::ephemeral() {
        return;
    }
    let Some(path) = keymap_path() else { return };
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(json) = serde_json::to_string_pretty(map) {
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, json).is_ok() {
            let _ = std::fs::rename(&tmp, &path);
        }
    }
}

/// `cmd-shift-d` and `shift-cmd-d` are the same shortcut: write each one
/// the way GPUI does. `None` if it isn't a shortcut.
pub fn normalize(keys: &str, cx: &App) -> Option<String> {
    let os = cx.platform_info().os;
    let strokes: Option<Vec<String>> = keys
        .split_whitespace()
        .map(|s| Keystroke::parse_with_os(s, os).ok().map(|k| k.unparse(os)))
        .collect();
    strokes.filter(|s| !s.is_empty()).map(|s| s.join(" "))
}

/// How a shortcut is shown in menus: `⇧⌘D`, modifiers in the macOS order.
pub fn display(keys: &str, cx: &App) -> String {
    let os = cx.platform_info().os;
    keys.split_whitespace()
        .filter_map(|s| Keystroke::parse_with_os(s, os).ok())
        .map(|k| {
            let m = k.modifiers;
            let mut out = String::new();
            for (on, sign) in [(m.function, "fn "), (m.control, "⌃"), (m.alt, "⌥"), (m.shift, "⇧"), (m.platform, "⌘")] {
                if on {
                    out.push_str(sign);
                }
            }
            let named = match k.key.as_str() {
                "enter" => Some("↩"),
                "escape" => Some("⎋"),
                "backspace" => Some("⌫"),
                "delete" => Some("⌦"),
                "tab" => Some("⇥"),
                "space" => Some("Space"),
                "home" => Some("↖"),
                "end" => Some("↘"),
                "pageup" => Some("⇞"),
                "pagedown" => Some("⇟"),
                _ => None,
            };
            match named {
                Some(n) => out.push_str(n),
                None => {
                    let key = Keystroke { modifiers: Default::default(), key: k.key.clone(), key_char: None };
                    out.push_str(&key.display(os).to_string());
                }
            }
            out
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Contexts whose shortcuts can meet: everything sits inside the main
/// window's `Workspace`; otherwise they must share a context name.
fn overlap(a: Option<&str>, b: Option<&str>) -> bool {
    let (Some(a), Some(b)) = (a, b) else { return true };
    if a == "Workspace" || b == "Workspace" {
        return true;
    }
    let names = |s: &str| s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_string).collect::<Vec<_>>();
    let (na, nb) = (names(a), names(b));
    na.iter().any(|n| nb.contains(n))
}

impl Registry {
    pub fn get(cx: &App) -> &Registry {
        cx.global::<Registry>()
    }

    pub fn commands(&self) -> &[Command] {
        &self.commands
    }

    pub fn command(&self, id: &str) -> Option<&Command> {
        self.commands.iter().find(|c| c.id.as_ref() == id)
    }

    /// The command's shortcuts now (active ones), strongest layer's choice.
    pub fn hotkeys(&self, id: &str) -> Vec<SharedString> {
        self.bindings.iter().filter(|b| b.active && b.command.as_ref() == id).map(|b| b.keys.clone()).collect()
    }

    /// Every resolved shortcut of a command, displaced ones included.
    pub fn bindings_of(&self, id: &str) -> Vec<Binding> {
        self.bindings.iter().filter(|b| b.command.as_ref() == id).cloned().collect()
    }

    /// The user changed the command's shortcuts.
    pub fn is_customized(&self, id: &str) -> bool {
        self.user.contains_key(id)
    }

    /// Resolve the layers into bindings (see the module docs).
    fn resolve(&mut self, cx: &App) {
        struct Candidate {
            command: usize,
            keys: String,
            layer: Layer,
        }
        let mut candidates = Vec::new();
        for (ix, c) in self.commands.iter().enumerate() {
            let (keys, layer): (Vec<String>, Layer) = match self.user.get(c.id.as_ref()) {
                Some(keys) => (keys.clone(), Layer::User),
                None => (
                    c.defaults.iter().map(|k| k.to_string()).collect(),
                    if c.is_plugin() { Layer::Plugin } else { Layer::Builtin },
                ),
            };
            for k in keys {
                if let Some(keys) = normalize(&k, cx) {
                    candidates.push(Candidate { command: ix, keys, layer });
                }
            }
        }
        let protected: Vec<String> = PROTECTED.iter().filter_map(|k| normalize(k, cx)).collect();
        let mut bindings = Vec::new();
        for cand in &candidates {
            let c = &self.commands[cand.command];
            let mut binding = Binding {
                command: c.id.clone(),
                keys: cand.keys.clone().into(),
                layer: cand.layer,
                conflict: None,
                active: true,
            };
            if cand.layer == Layer::Plugin && protected.contains(&cand.keys) {
                binding.active = false;
            }
            // A stronger layer's binding of the same keys where both apply.
            let stronger = candidates.iter().find(|o| {
                o.keys == cand.keys
                    && o.command != cand.command
                    && (o.layer > cand.layer && !(o.layer == Layer::Plugin && protected.contains(&o.keys)))
                    && overlap(self.commands[o.command].context.as_deref(), c.context.as_deref())
            });
            let weaker = candidates.iter().find(|o| {
                o.keys == cand.keys
                    && o.command != cand.command
                    && o.layer < cand.layer
                    && overlap(self.commands[o.command].context.as_deref(), c.context.as_deref())
            });
            if let Some(o) = stronger {
                binding.active = false;
                binding.conflict = Some(self.commands[o.command].id.clone());
            } else if !binding.active {
                // A protected shortcut: Safire's own command keeps it.
                binding.conflict = candidates
                    .iter()
                    .find(|o| o.keys == cand.keys && o.layer == Layer::Builtin)
                    .map(|o| self.commands[o.command].id.clone());
            } else if let Some(o) = weaker {
                binding.conflict = Some(self.commands[o.command].id.clone());
            }
            bindings.push(binding);
        }
        bindings.sort_by_key(|b| b.layer);
        self.bindings = bindings;
    }

    fn key_bindings(&self, cx: &App) -> Vec<KeyBinding> {
        let mut out = Vec::new();
        for b in self.bindings.iter().filter(|b| b.active) {
            let Some(c) = self.command(&b.command) else { continue };
            let predicate = match &c.context {
                Some(ctx) => match KeyBindingContextPredicate::parse(ctx) {
                    Ok(p) => Some(Rc::new(p)),
                    Err(_) => continue,
                },
                None => None,
            };
            if let Ok(binding) = KeyBinding::load(&b.keys, c.action.boxed_clone(), predicate, false, None, cx) {
                out.push(binding);
            }
        }
        out
    }
}

/// Resolve the shortcuts and give them to GPUI and the menu bar.
fn apply(cx: &mut App) {
    let bindings = cx.update_global(|r: &mut Registry, cx| {
        r.resolve(cx);
        r.version += 1;
        let mut all = r.base.clone();
        all.extend(r.key_bindings(cx));
        all
    });
    cx.clear_key_bindings();
    cx.bind_keys(bindings);
    crate::refresh_menus(cx);
}

/// Set up the registry. Call after every module has bound its own
/// (unmanaged) keys: those are kept as they are.
pub fn init(cx: &mut App) {
    let base: Vec<KeyBinding> = cx.key_bindings().borrow().bindings().cloned().collect();
    cx.set_global(Registry { commands: builtin_commands(), user: load_user_keymap(), base, bindings: Vec::new(), version: 0 });
    cx.on_action(|a: &RunCommand, cx| {
        run_plugin_command(&a.id, a.source, None, cx);
    });
    apply(cx);
}

/// Change a command's shortcuts (Settings ▸ Keyboard). `None` restores the
/// defaults.
pub fn set_hotkeys(id: &str, keys: Option<Vec<String>>, cx: &mut App) {
    cx.update_global(|r: &mut Registry, cx| {
        match keys {
            Some(keys) => {
                let keys = keys.iter().filter_map(|k| normalize(k, cx)).collect();
                r.user.insert(id.to_string(), keys);
            }
            None => {
                r.user.remove(id);
            }
        }
        save_user_keymap(&r.user);
    });
    apply(cx);
    crate::plugins::keymap_changed(cx);
}

/// Restore every default shortcut.
pub fn reset_all(cx: &mut App) {
    cx.update_global(|r: &mut Registry, _| {
        r.user.clear();
        save_user_keymap(&r.user);
    });
    apply(cx);
    crate::plugins::keymap_changed(cx);
}

/// Add (or replace) a plugin's command.
pub fn add_plugin_command(cmd: PluginCommand, cx: &mut App) {
    cx.update_global(|r: &mut Registry, _| {
        r.commands.retain(|c| c.id != cmd.id);
        r.commands.push(Command {
            action: Box::new(RunCommand { id: cmd.id.clone(), source: Source::Hotkey }),
            id: cmd.id,
            name: cmd.name,
            category: cmd.plugin_name,
            defaults: cmd.hotkeys,
            context: Some(cmd.when.context().into()),
            owner: Owner::Plugin(cmd.plugin),
            palette: !cmd.hidden,
            when: cmd.when,
            menus: cmd.menus,
            enabled: true,
            checked: false,
        });
    });
    schedule_apply(cx);
}

/// Change a plugin command's name, enabled state or checkmark.
pub fn update_plugin_command(id: &str, f: impl FnOnce(&mut Command), cx: &mut App) {
    let found = cx.update_global(|r: &mut Registry, _| {
        let c = r.commands.iter_mut().find(|c| c.id.as_ref() == id && c.is_plugin())?;
        f(c);
        r.version += 1;
        Some(())
    });
    if found.is_some() {
        crate::refresh_menus(cx);
    }
}

pub fn remove_plugin_command(id: &str, cx: &mut App) {
    cx.update_global(|r: &mut Registry, _| r.commands.retain(|c| c.id.as_ref() != id || !c.is_plugin()));
    schedule_apply(cx);
}

/// Remove every command of a plugin.
pub fn remove_plugin(plugin: &str, cx: &mut App) {
    cx.update_global(|r: &mut Registry, _| r.commands.retain(|c| c.owner != Owner::Plugin(plugin.to_string().into())));
    schedule_apply(cx);
}

/// Several plugin commands usually come at once (a plugin's `onload`):
/// rebuild the keymap and menus once, after them.
fn schedule_apply(cx: &mut App) {
    #[derive(Default)]
    struct Pending(bool);
    impl Global for Pending {}
    if cx.default_global::<Pending>().0 {
        return;
    }
    cx.global_mut::<Pending>().0 = true;
    cx.defer(|cx| {
        cx.global_mut::<Pending>().0 = false;
        apply(cx);
        crate::plugins::keymap_changed(cx);
    });
}

/// Run any command by id: a built-in one in the main window (where the
/// user is working), a plugin's on the plugin thread.
pub fn run(id: &str, source: Source, args: Option<serde_json::Value>, cx: &mut App) -> bool {
    let Some(cmd) = Registry::get(cx).command(id) else { return false };
    crate::plugins::command_ran(id, source, cx);
    if cmd.is_plugin() {
        return run_plugin_command(id, source, args, cx);
    }
    let action = cmd.action.boxed_clone();
    crate::with_main_window(cx, move |window, cx| window.dispatch_action(action, cx));
    true
}

fn run_plugin_command(id: &str, source: Source, args: Option<serde_json::Value>, cx: &mut App) -> bool {
    let Some(cmd) = Registry::get(cx).command(id) else { return false };
    if !cmd.enabled || !crate::plugins::when_holds(cmd.when, cx) {
        return false;
    }
    let Owner::Plugin(plugin) = cmd.owner.clone() else { return false };
    crate::plugins::run_command(&plugin, id, source, args, cx);
    true
}

/// Plugin commands placed in a menu of the menu bar (`File`, `Go`, …), in
/// the order they were added.
pub fn menu_items(menu: &str, cx: &App) -> Vec<gpui::MenuItem> {
    let Some(r) = cx.try_global::<Registry>() else { return Vec::new() };
    let mut items = Vec::new();
    let mut last_group: Option<Option<SharedString>> = None;
    for c in r.commands.iter().filter(|c| c.is_plugin()) {
        let Some(place) = c.menus.iter().find(|m| m.menu.as_ref() == menu) else { continue };
        if last_group.as_ref() != Some(&place.group) {
            items.push(gpui::MenuItem::separator());
            last_group = Some(place.group.clone());
        }
        items.push(plugin_menu_item(c));
    }
    items
}

fn plugin_menu_item(c: &Command) -> gpui::MenuItem {
    gpui::MenuItem::action(c.name.clone(), RunCommand { id: c.id.clone(), source: Source::Menu })
        .checked(c.checked)
        .disabled(!c.enabled)
}

/// The Plugins menu: a submenu per plugin with its commands that have no
/// place of their own in the menu bar. None if there are none.
pub fn plugins_menu(cx: &App) -> Option<gpui::Menu> {
    let r = cx.try_global::<Registry>()?;
    let mut by_plugin: Vec<(SharedString, Vec<gpui::MenuItem>)> = Vec::new();
    for c in r.commands.iter().filter(|c| c.is_plugin() && c.palette && c.menus.iter().all(|m| m.menu.as_ref() == "Plugins")) {
        match by_plugin.iter_mut().find(|(name, _)| *name == c.category) {
            Some((_, items)) => items.push(plugin_menu_item(c)),
            None => by_plugin.push((c.category.clone(), vec![plugin_menu_item(c)])),
        }
    }
    if by_plugin.is_empty() {
        return None;
    }
    let items = by_plugin
        .into_iter()
        .map(|(name, items)| gpui::MenuItem::submenu(gpui::Menu { name, items, disabled: false }))
        .collect();
    Some(gpui::Menu { name: "Plugins".into(), items, disabled: false })
}

/// Commands for the palette: "Category: Name", its shortcut, its id.
pub fn palette_entries(cx: &App) -> Vec<(SharedString, SharedString, SharedString)> {
    let r = Registry::get(cx);
    r.commands
        .iter()
        .filter(|c| c.palette && c.enabled && (!c.is_plugin() || crate::plugins::when_holds(c.when, cx)))
        .map(|c| {
            let keys = r.hotkeys(&c.id).first().map(|k| display(k, cx)).unwrap_or_default();
            (c.title().into(), keys.into(), c.id.clone())
        })
        .collect()
}

/// Safire's own commands. Ids are API: plugins run them by id and
/// `keymap.json` names them, so they never change.
fn builtin_commands() -> Vec<Command> {
    use crate::{
        About, ActualSize, BringAllToFront, CloseWindow, Help, Hide, HideOthers, Minimize, OpenSettings, Quit, ShowAll,
        StopSpeaking, ToggleFullScreen, Zoom, ZoomIn, ZoomOut,
    };
    let ed = Some("Editor");
    let find = Some("Editor || FindBar");
    let pl = Some("PlannerList");
    macro_rules! cmd {
        ($($t:tt)*) => { Command::builtin($($t)*) };
    }
    vec![
        // -- App --
        cmd!("app.about", "About Safire", "App", About, &[], None),
        cmd!("app.settings", "Settings…", "App", OpenSettings, &["cmd-,"], None),
        cmd!("app.hide", "Hide Safire", "App", Hide, &["cmd-h"], None),
        cmd!("app.hide-others", "Hide Others", "App", HideOthers, &["alt-cmd-h"], None),
        cmd!("app.show-all", "Show All", "App", ShowAll, &[], None),
        cmd!("app.quit", "Quit Safire", "App", Quit, &["cmd-q"], None),
        // -- File --
        cmd!("file.new-note", "New Note", "File", w::NewNote, &["cmd-n"], None),
        cmd!("file.new-folder", "New Folder", "File", w::NewFolder, &["cmd-shift-n"], None),
        cmd!("file.open-note", "Open Note…", "File", w::QuickOpen, &["cmd-o"], None),
        cmd!("file.command-palette", "Command Palette…", "File", w::CommandPalette, &["cmd-p", "cmd-shift-p"], None),
        cmd!("file.open-folder", "Open Folder…", "File", w::OpenFolder, &["cmd-shift-o"], None),
        cmd!("file.close-window", "Close Window", "File", CloseWindow, &["cmd-w"], None),
        cmd!("file.save", "Save", "File", w::Save, &["cmd-s"], None),
        cmd!("file.rename", "Rename…", "File", w::RenameNote, &["f2"], None),
        cmd!("file.mark-checklist", "Mark as Checklist", "File", e::ToggleChecklistNote, &[], None),
        cmd!("file.reveal-in-finder", "Reveal in Finder", "File", w::RevealInFinder, &[], None),
        cmd!("file.move-to-trash", "Move to Trash", "File", w::DeleteNote, &[], None),
        // -- Edit --
        cmd!("edit.undo", "Undo", "Edit", e::Undo, &["cmd-z"], ed),
        cmd!("edit.redo", "Redo", "Edit", e::Redo, &["cmd-shift-z"], ed),
        cmd!("edit.cut", "Cut", "Edit", e::Cut, &["cmd-x"], ed),
        cmd!("edit.copy", "Copy", "Edit", e::Copy, &["cmd-c"], ed),
        cmd!("edit.paste", "Paste", "Edit", e::Paste, &["cmd-v"], ed),
        cmd!("edit.paste-plain", "Paste and Match Style", "Edit", e::PasteAndMatchStyle, &["alt-shift-cmd-v"], ed),
        cmd!("edit.delete", "Delete", "Edit", e::DeleteSelection, &[], ed),
        cmd!("edit.select-all", "Select All", "Edit", e::SelectAll, &["cmd-a"], ed),
        cmd!("edit.find", "Find…", "Edit", e::Find, &["cmd-f"], find),
        cmd!("edit.find-replace", "Find and Replace…", "Edit", e::FindAndReplace, &["alt-cmd-f"], find),
        cmd!("edit.find-next", "Find Next", "Edit", e::FindNext, &["cmd-g"], find),
        cmd!("edit.find-previous", "Find Previous", "Edit", e::FindPrevious, &["cmd-shift-g"], find),
        cmd!("edit.use-selection-for-find", "Use Selection for Find", "Edit", e::UseSelectionForFind, &["cmd-e"], ed),
        cmd!("edit.jump-to-selection", "Jump to Selection", "Edit", e::JumpToSelection, &["cmd-j"], ed),
        cmd!("edit.upper-case", "Make Upper Case", "Edit", e::MakeUpperCase, &[], ed),
        cmd!("edit.lower-case", "Make Lower Case", "Edit", e::MakeLowerCase, &[], ed),
        cmd!("edit.capitalize", "Capitalize", "Edit", e::Capitalize, &[], ed),
        cmd!("edit.start-speaking", "Start Speaking", "Edit", e::StartSpeaking, &[], ed),
        cmd!("edit.stop-speaking", "Stop Speaking", "Edit", StopSpeaking, &[], None),
        cmd!("edit.move-line-up", "Move Line Up", "Edit", e::MoveLineUp, &["alt-up"], ed),
        cmd!("edit.move-line-down", "Move Line Down", "Edit", e::MoveLineDown, &["alt-down"], ed),
        cmd!("edit.duplicate-line", "Duplicate Line", "Edit", e::DuplicateLine, &["cmd-shift-d"], ed),
        cmd!("edit.delete-line", "Delete Line", "Edit", e::DeleteLine, &["cmd-shift-k"], ed),
        cmd!("edit.emoji", "Emoji & Symbols", "Edit", e::ShowCharacterPalette, &["ctrl-cmd-space"], ed),
        // -- Format --
        cmd!("format.bold", "Bold", "Format", e::Bold, &["cmd-b"], ed),
        cmd!("format.italic", "Italic", "Format", e::Italic, &["cmd-i"], ed),
        cmd!("format.strikethrough", "Strikethrough", "Format", e::Strikethrough, &["cmd-shift-x"], ed),
        cmd!("format.highlight", "Highlight", "Format", e::Highlight, &["cmd-shift-h"], ed),
        cmd!("format.code", "Inline Code", "Format", e::InlineCode, &["cmd-shift-c"], ed),
        cmd!("format.link", "Link", "Format", e::InsertLink, &["cmd-k"], ed),
        cmd!("format.toggle-task", "Toggle Checklist", "Format", e::ToggleTask, &["cmd-l", "cmd-enter"], ed),
        cmd!("format.insert-table", "Insert Table", "Format", e::InsertTable, &[], ed),
        cmd!("format.body", "Body Text", "Format", e::Heading0, &[], ed),
        cmd!("format.heading-1", "Heading 1", "Format", e::Heading1, &["cmd-1"], ed),
        cmd!("format.heading-2", "Heading 2", "Format", e::Heading2, &["cmd-2"], ed),
        cmd!("format.heading-3", "Heading 3", "Format", e::Heading3, &["cmd-3"], ed),
        cmd!("format.heading-4", "Heading 4", "Format", e::Heading4, &["cmd-4"], ed),
        cmd!("format.heading-5", "Heading 5", "Format", e::Heading5, &["cmd-5"], ed),
        cmd!("format.heading-6", "Heading 6", "Format", e::Heading6, &["cmd-6"], ed),
        // -- View --
        cmd!("view.sidebar", "Toggle Sidebar", "View", w::ToggleSidebar, &["cmd-\\", "ctrl-cmd-s"], None),
        cmd!("view.planner", "Planner", "View", w::TogglePlanner, &["cmd-t"], None),
        cmd!("view.reading", "Reading View", "View", w::ToggleReadingView, &["cmd-shift-e"], None),
        cmd!("view.actual-size", "Actual Size", "View", ActualSize, &["cmd-0"], None),
        cmd!("view.zoom-in", "Zoom In", "View", ZoomIn, &["cmd-+", "cmd-="], None),
        cmd!("view.zoom-out", "Zoom Out", "View", ZoomOut, &["cmd--"], None),
        cmd!("view.full-screen", "Enter Full Screen", "View", ToggleFullScreen, &["ctrl-cmd-f"], None),
        // -- Go --
        cmd!("go.back", "Back", "Go", w::GoBack, &["cmd-[", "cmd-alt-left"], None),
        cmd!("go.forward", "Forward", "Go", w::GoForward, &["cmd-]", "cmd-alt-right"], None),
        // -- Window, Help --
        cmd!("window.minimize", "Minimize", "Window", Minimize, &["cmd-m"], None),
        cmd!("window.zoom", "Zoom", "Window", Zoom, &[], None),
        cmd!("window.bring-all-to-front", "Bring All to Front", "Window", BringAllToFront, &[], None),
        cmd!("help.safire-help", "Safire Help", "Help", Help, &[], None),
        // -- Planner (while it has focus) --
        cmd!("planner.toggle-done", "Mark Done", "Planner", p::ToggleDone, &["space"], pl).quiet(),
        cmd!("planner.open-task", "Show in Note", "Planner", p::OpenTask, &["enter"], pl).quiet(),
        cmd!("planner.next-day", "Plan for Next Day", "Planner", p::NextDay, &["ctrl-]"], pl).quiet(),
        cmd!("planner.previous-day", "Plan for Previous Day", "Planner", p::PreviousDay, &["ctrl-["], pl).quiet(),
        cmd!("planner.unplan", "Unplan", "Planner", p::Unplan, &["backspace", "delete"], pl).quiet(),
        cmd!("planner.close", "Close Planner", "Planner", p::ClosePlanner, &["escape"], Some("PlannerList || PlannerFilter")).quiet(),
        // -- Text editing (the editor's keys) --
        cmd!("text.move-left", "Move Left", "Text", e::MoveLeft, &["left", "ctrl-b"], ed).quiet(),
        cmd!("text.move-right", "Move Right", "Text", e::MoveRight, &["right", "ctrl-f"], ed).quiet(),
        cmd!("text.move-up", "Move Up", "Text", e::MoveUp, &["up", "ctrl-p"], ed).quiet(),
        cmd!("text.move-down", "Move Down", "Text", e::MoveDown, &["down", "ctrl-n"], ed).quiet(),
        cmd!("text.move-word-left", "Move to Word Start", "Text", e::MoveWordLeft, &["alt-left"], ed).quiet(),
        cmd!("text.move-word-right", "Move to Word End", "Text", e::MoveWordRight, &["alt-right"], ed).quiet(),
        cmd!("text.move-line-start", "Move to Line Start", "Text", e::MoveLineStart, &["cmd-left", "home", "ctrl-a"], ed).quiet(),
        cmd!("text.move-line-end", "Move to Line End", "Text", e::MoveLineEnd, &["cmd-right", "end", "ctrl-e"], ed).quiet(),
        cmd!("text.move-doc-start", "Move to Beginning", "Text", e::MoveDocStart, &["cmd-up"], ed).quiet(),
        cmd!("text.move-doc-end", "Move to End", "Text", e::MoveDocEnd, &["cmd-down"], ed).quiet(),
        cmd!("text.page-up", "Page Up", "Text", e::PageUp, &["pageup"], ed).quiet(),
        cmd!("text.page-down", "Page Down", "Text", e::PageDown, &["pagedown"], ed).quiet(),
        cmd!("text.select-left", "Select Left", "Text", e::SelectLeft, &["shift-left"], ed).quiet(),
        cmd!("text.select-right", "Select Right", "Text", e::SelectRight, &["shift-right"], ed).quiet(),
        cmd!("text.select-up", "Select Up", "Text", e::SelectUp, &["shift-up"], ed).quiet(),
        cmd!("text.select-down", "Select Down", "Text", e::SelectDown, &["shift-down"], ed).quiet(),
        cmd!("text.select-word-left", "Select to Word Start", "Text", e::SelectWordLeft, &["alt-shift-left"], ed).quiet(),
        cmd!("text.select-word-right", "Select to Word End", "Text", e::SelectWordRight, &["alt-shift-right"], ed).quiet(),
        cmd!("text.select-line-start", "Select to Line Start", "Text", e::SelectLineStart, &["cmd-shift-left", "shift-home"], ed).quiet(),
        cmd!("text.select-line-end", "Select to Line End", "Text", e::SelectLineEnd, &["cmd-shift-right", "shift-end"], ed).quiet(),
        cmd!("text.select-doc-start", "Select to Beginning", "Text", e::SelectDocStart, &["cmd-shift-up"], ed).quiet(),
        cmd!("text.select-doc-end", "Select to End", "Text", e::SelectDocEnd, &["cmd-shift-down"], ed).quiet(),
        cmd!("text.select-page-up", "Select Page Up", "Text", e::SelectPageUp, &["shift-pageup"], ed).quiet(),
        cmd!("text.select-page-down", "Select Page Down", "Text", e::SelectPageDown, &["shift-pagedown"], ed).quiet(),
        cmd!("text.delete-backward", "Delete Backward", "Text", e::Backspace, &["backspace", "shift-backspace", "ctrl-h"], ed).quiet(),
        cmd!("text.delete-forward", "Delete Forward", "Text", e::Delete, &["delete", "ctrl-d"], ed).quiet(),
        cmd!("text.delete-word-left", "Delete Word Backward", "Text", e::DeleteWordLeft, &["alt-backspace"], ed).quiet(),
        cmd!("text.delete-word-right", "Delete Word Forward", "Text", e::DeleteWordRight, &["alt-delete"], ed).quiet(),
        cmd!("text.delete-to-line-start", "Delete to Line Start", "Text", e::DeleteToLineStart, &["cmd-backspace"], ed).quiet(),
        cmd!("text.delete-to-line-end", "Delete to Line End", "Text", e::DeleteToLineEnd, &["cmd-delete", "ctrl-k"], ed).quiet(),
        cmd!("text.newline", "New Line", "Text", e::Newline, &["enter"], ed).quiet(),
        cmd!("text.soft-newline", "Line Break", "Text", e::SoftNewline, &["shift-enter"], ed).quiet(),
        cmd!("text.indent", "Indent", "Text", e::Tab, &["tab"], ed).quiet(),
        cmd!("text.outdent", "Outdent", "Text", e::Outdent, &["shift-tab"], ed).quiet(),
        cmd!("text.cancel", "Cancel", "Text", e::Cancel, &["escape"], ed).quiet(),
    ]
}

/// Every command, for plugins (`app.commands.list()`).
pub fn infos(cx: &App) -> Vec<serde_json::Value> {
    let r = Registry::get(cx);
    r.commands
        .iter()
        .map(|c| {
            serde_json::json!({
                "id": c.id.as_ref(),
                "name": c.name.as_ref(),
                "owner": match &c.owner { Owner::Builtin => "safire".to_string(), Owner::Plugin(p) => p.to_string() },
                "hotkeys": r.hotkeys(&c.id).iter().map(|k| k.to_string()).collect::<Vec<_>>(),
                "when": c.when.as_str(),
            })
        })
        .collect()
}

/// Every shortcut by key, for plugins (`app.keymap.commandFor`).
pub fn active_keymap(cx: &App) -> HashMap<String, Vec<(String, String)>> {
    let r = Registry::get(cx);
    let mut out: HashMap<String, Vec<(String, String)>> = HashMap::new();
    for b in r.bindings.iter().filter(|b| b.active) {
        let when = r.command(&b.command).map(|c| c.context.as_deref().unwrap_or("").to_string()).unwrap_or_default();
        out.entry(b.keys.to_string()).or_default().push((b.command.to_string(), when));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contexts_overlap() {
        assert!(overlap(None, Some("Editor")));
        assert!(overlap(Some("Workspace"), Some("PlannerList")));
        assert!(overlap(Some("Editor || FindBar"), Some("FindBar")));
        assert!(!overlap(Some("Editor"), Some("PlannerList")));
        assert!(!overlap(Some("PlannerList || PlannerFilter"), Some("Editor")));
    }
}
