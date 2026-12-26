//! Shortcuts: parsing and writing them the way keymap.json stores them,
//! showing them in menus, and resolving the layers (Sunderstone's defaults <
//! the user's keymap.json) into active bindings, and the key table the
//! shells dispatch keys with.
//!
//! A shortcut taken by a stronger layer is removed from the weaker one
//! wherever both would apply, so a key always does one thing.

use std::collections::{BTreeMap, HashMap};

/// One key press with modifiers, written GPUI style: modifiers in the order
/// `fn-ctrl-alt-cmd-shift-`, then the key name (`enter`, `left`, `f2`, `[`, `-` …).
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct KeyStroke {
    pub function: bool,
    pub control: bool,
    pub option: bool,
    pub command: bool,
    pub shift: bool,
    /// Lowercase key name: a character (`a`, `[`, `-`) or a named key.
    pub key: String,
}

impl KeyStroke {
    /// Parses `cmd-shift-d`, `shift-cmd-d`, `cmd--`, `ctrl-[`, `D` (= shift-d).
    pub fn parse(source: &str) -> Option<KeyStroke> {
        if source.is_empty() {
            return None;
        }
        let mut parts: Vec<&str> = source.split('-').collect();
        // A trailing "-" key splits into two empty parts: `cmd--` → ["cmd", "", ""].
        let mut key: Option<String> = None;
        let n = parts.len();
        if n >= 2 && parts[n - 1].is_empty() && parts[n - 2].is_empty() {
            parts.truncate(n - 2);
            key = Some("-".into());
        }
        let mut stroke = KeyStroke::default();
        let last = parts.len().saturating_sub(1);
        for (i, part) in parts.iter().enumerate() {
            match part.to_lowercase().as_str() {
                "ctrl" => stroke.control = true,
                "alt" => stroke.option = true,
                "shift" => stroke.shift = true,
                "fn" => stroke.function = true,
                "cmd" | "super" | "win" | "secondary" => stroke.command = true,
                _ => {
                    if key.is_some() || i != last || part.is_empty() {
                        return None;
                    }
                    let mut chars = part.chars();
                    if let (Some(c), None) = (chars.next(), chars.next())
                        && c.is_ascii_uppercase()
                    {
                        stroke.shift = true;
                    }
                    key = Some(part.to_lowercase());
                }
            }
        }
        stroke.key = key.filter(|k| !k.is_empty())?;
        Some(stroke)
    }

    /// The canonical form, as keymap.json stores it.
    pub fn canonical(&self) -> String {
        let mut s = String::new();
        if self.function {
            s += "fn-";
        }
        if self.control {
            s += "ctrl-";
        }
        if self.option {
            s += "alt-";
        }
        if self.command {
            s += "cmd-";
        }
        if self.shift {
            s += "shift-";
        }
        s + &self.key
    }

    /// How menus show it: `⇧⌘D`, modifiers in the macOS order.
    pub fn display(&self) -> String {
        let mut s = String::new();
        if self.function {
            s += "fn ";
        }
        if self.control {
            s += "⌃";
        }
        if self.option {
            s += "⌥";
        }
        if self.shift {
            s += "⇧";
        }
        if self.command {
            s += "⌘";
        }
        s + &display_name(&self.key)
    }

    /// ⌘, ⌃, ⌥ or fn is held (⇧ alone doesn't count).
    pub fn has_command_modifier(&self) -> bool {
        self.command || self.control || self.option || self.function
    }

    pub fn is_function_key(&self) -> bool {
        self.key.len() >= 2 && self.key.starts_with('f') && self.key[1..].parse::<u32>().is_ok()
    }
}

fn display_name(key: &str) -> String {
    match key {
        "enter" => "↩".into(),
        "escape" => "⎋".into(),
        "backspace" => "⌫".into(),
        "delete" => "⌦".into(),
        "tab" => "⇥".into(),
        "space" => "Space".into(),
        "home" => "↖".into(),
        "end" => "↘".into(),
        "pageup" => "⇞".into(),
        "pagedown" => "⇟".into(),
        "left" => "←".into(),
        "right" => "→".into(),
        "up" => "↑".into(),
        "down" => "↓".into(),
        _ => key.to_uppercase(),
    }
}

/// `cmd-shift-d` and `shift-cmd-d` are the same shortcut: each stroke
/// written canonically, strokes separated by one space. `None` if it isn't one.
pub fn normalize(keys: &str) -> Option<String> {
    let strokes: Option<Vec<KeyStroke>> = keys.split_whitespace().map(KeyStroke::parse).collect();
    let strokes = strokes?;
    if strokes.is_empty() {
        return None;
    }
    Some(strokes.iter().map(KeyStroke::canonical).collect::<Vec<_>>().join(" "))
}

/// `⇧⌘D`, for menus and the Keyboard page.
pub fn display(keys: &str) -> String {
    keys.split_whitespace().filter_map(KeyStroke::parse).map(|k| k.display()).collect::<Vec<_>>().join(" ")
}

/// The layer a shortcut comes from, weakest first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum KeyLayer {
    /// Sunderstone's defaults.
    Builtin,
    /// keymap.json.
    User,
}

/// What the resolver needs to know about a command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CommandKeys {
    pub id: String,
    pub defaults: Vec<String>,
    /// Where its shortcuts apply (`None`: everywhere). Context names:
    /// `Workspace`, `Editor`, `FindBar`; `Editor || FindBar`.
    pub context: Option<String>,
}

/// One shortcut of one command, after resolving the layers.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyBinding {
    pub command: String,
    /// Canonical, e.g. `cmd-shift-left`.
    pub keys: String,
    pub layer: KeyLayer,
    /// The command whose shortcut this displaced (when active) or that
    /// displaced it (when not).
    pub conflict: Option<String>,
    pub active: bool,
}

fn context_names(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty())
}

/// Contexts whose shortcuts can meet: everything sits inside the main
/// window's `Workspace`; otherwise they must share a context name.
pub fn overlap(a: Option<&str>, b: Option<&str>) -> bool {
    let (Some(a), Some(b)) = (a, b) else { return true };
    if a == "Workspace" || b == "Workspace" {
        return true;
    }
    context_names(a).any(|x| context_names(b).any(|y| x == y))
}

/// Resolves the layers into bindings, in layer order (stable within one).
pub fn resolve(commands: &[CommandKeys], user: &BTreeMap<String, Vec<String>>) -> Vec<KeyBinding> {
    struct Candidate {
        command: usize,
        keys: String,
        layer: KeyLayer,
    }
    let mut candidates: Vec<Candidate> = Vec::new();
    for (ix, c) in commands.iter().enumerate() {
        let (keys, layer) = match user.get(&c.id) {
            Some(keys) => (keys, KeyLayer::User),
            None => (&c.defaults, KeyLayer::Builtin),
        };
        for k in keys {
            if let Some(keys) = normalize(k) {
                candidates.push(Candidate { command: ix, keys, layer });
            }
        }
    }
    let ctx = |ix: usize| commands[ix].context.as_deref();
    let mut bindings: Vec<KeyBinding> = Vec::with_capacity(candidates.len());
    for cand in &candidates {
        let c = &commands[cand.command];
        let mut b = KeyBinding { command: c.id.clone(), keys: cand.keys.clone(), layer: cand.layer, conflict: None, active: true };
        let stronger = candidates.iter().find(|o| {
            o.keys == cand.keys && o.command != cand.command && o.layer > cand.layer && overlap(ctx(o.command), c.context.as_deref())
        });
        let weaker = candidates.iter().find(|o| {
            o.keys == cand.keys && o.command != cand.command && o.layer < cand.layer && overlap(ctx(o.command), c.context.as_deref())
        });
        if let Some(o) = stronger {
            b.active = false;
            b.conflict = Some(commands[o.command].id.clone());
        } else if let Some(o) = weaker {
            b.conflict = Some(commands[o.command].id.clone());
        }
        bindings.push(b);
    }
    // Stable: within a layer, registration order.
    bindings.sort_by_key(|b| b.layer);
    bindings
}

/// Whether a key typed on the Keyboard page can be a shortcut of `command`:
/// it needs ⌘, ⌃, ⌥ or fn (⇧ alone isn't enough) or must be an F-key,
/// except for text editing commands.
pub fn acceptable(stroke: &KeyStroke, command: &str) -> bool {
    if command.starts_with("text.") {
        return true;
    }
    stroke.has_command_modifier() || stroke.is_function_key()
}

// ----- keymap.json ------------------------------------------------------------

/// The user's shortcuts from keymap.json: command id → keys (empty: none).
/// Anything that isn't a list of strings is skipped.
pub fn parse_keymap(json: &str) -> BTreeMap<String, Vec<String>> {
    let Ok(serde_json::Value::Object(map)) = serde_json::from_str::<serde_json::Value>(json) else { return BTreeMap::new() };
    let mut out = BTreeMap::new();
    let mut renamed = Vec::new();
    for (id, keys) in map {
        let Some(keys) = keys.as_array().and_then(|a| a.iter().map(|k| k.as_str().map(str::to_string)).collect::<Option<Vec<_>>>()) else {
            continue;
        };
        match RENAMED.iter().find(|(old, _)| *old == id) {
            Some((_, new)) => renamed.push((new.to_string(), keys)),
            None => {
                out.insert(id, keys);
            }
        }
    }
    // An old id binds its new one, unless the file names the new one too.
    for (id, keys) in renamed {
        out.entry(id).or_insert(keys);
    }
    out
}

/// Commands that were renamed, old id → new: shortcuts keymap.json gives
/// an old id are the new one's.
pub const RENAMED: &[(&str, &str)] = &[
    ("outline.move-up", "list.move-up"),
    ("outline.move-down", "list.move-down"),
    ("outline.fold", "list.fold"),
    ("outline.unfold", "list.unfold"),
    ("outline.fold-all", "list.fold-all"),
    ("outline.unfold-all", "list.unfold-all"),
    ("outline.focus", "list.focus"),
    ("outline.unfocus", "list.unfocus"),
    ("outline.previous-block", "list.previous-item"),
    ("outline.next-block", "list.next-item"),
    ("outline.copy-link", "list.copy-link"),
];

pub fn keymap_json(user: &BTreeMap<String, Vec<String>>) -> String {
    serde_json::to_string_pretty(user).unwrap_or_else(|_| "{}".into())
}

// ----- the key table the shells dispatch with -----------------------------------

/// What a shell needs to dispatch a key press: the active bindings and, per
/// command, where it applies. Built by the core whenever bindings change;
/// the shell calls [`KeyTable::command_for`] and [`KeyTable::chord_start`]
/// on each key press, synchronously.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct KeyTable {
    /// Every binding, active or not (the Keyboard page lists them).
    pub bindings: Vec<KeyBinding>,
    /// Bumped on every rebuild.
    pub version: u64,
    commands: HashMap<String, TableCommand>,
    /// Active keys → commands, in binding order.
    active: BTreeMap<String, Vec<String>>,
}

#[derive(Clone, Debug, Default, PartialEq)]
struct TableCommand {
    context: Option<String>,
    defaults: Vec<String>,
    in_menu: bool,
    customized: bool,
}

impl KeyTable {
    /// The table for `commands` (each with whether it has a menu item).
    pub fn build(commands: &[(CommandKeys, bool)], user: &BTreeMap<String, Vec<String>>, version: u64) -> KeyTable {
        let keys: Vec<CommandKeys> = commands.iter().map(|(k, _)| k.clone()).collect();
        let bindings = resolve(&keys, user);
        let mut active: BTreeMap<String, Vec<String>> = BTreeMap::new();
        for b in bindings.iter().filter(|b| b.active) {
            active.entry(b.keys.clone()).or_default().push(b.command.clone());
        }
        let commands = commands
            .iter()
            .map(|(c, in_menu)| {
                (
                    c.id.clone(),
                    TableCommand {
                        context: c.context.clone(),
                        defaults: c.defaults.iter().filter_map(|k| normalize(k)).collect(),
                        in_menu: *in_menu,
                        customized: user.contains_key(&c.id),
                    },
                )
            })
            .collect();
        KeyTable { bindings, version, commands, active }
    }

    /// The command's active shortcuts, strongest layer's choice.
    pub fn hotkeys(&self, id: &str) -> Vec<&str> {
        self.bindings.iter().filter(|b| b.active && b.command == id).map(|b| b.keys.as_str()).collect()
    }

    pub fn bindings_of(&self, id: &str) -> Vec<&KeyBinding> {
        self.bindings.iter().filter(|b| b.command == id).collect()
    }

    pub fn is_customized(&self, id: &str) -> bool {
        self.commands.get(id).is_some_and(|c| c.customized)
    }

    fn applies(&self, id: &str, contexts: &[&str]) -> bool {
        match self.commands.get(id).and_then(|c| c.context.as_deref()) {
            None => true,
            Some(ctx) => context_names(ctx).any(|n| contexts.contains(&n)),
        }
    }

    fn depth(&self, id: &str) -> u8 {
        match self.commands.get(id).and_then(|c| c.context.as_deref()) {
            None => 0,
            Some("Workspace") => 1,
            Some(_) => 2,
        }
    }

    /// The command a key press runs in `contexts` (each way of writing the
    /// press is one of `keys`), unless its own menu item or the text system
    /// handles it anyway (then `None`, and the shell lets the key through).
    pub fn command_for(&self, keys: &[String], contexts: &[&str]) -> Option<&str> {
        for k in keys {
            let Some(candidates) = self.active.get(k) else { continue };
            let mut ranked: Vec<&String> = candidates.iter().filter(|c| self.applies(c, contexts)).collect();
            // Deepest context first: Editor before Workspace before global.
            ranked.sort_by_key(|c| std::cmp::Reverse(self.depth(c)));
            let Some(c) = ranked.first() else { continue };
            let info = self.commands.get(c.as_str());
            // A menu item's own key equivalent: the menu bar handles it.
            if info.is_some_and(|i| i.in_menu) && self.hotkeys(c).first() == Some(&k.as_str()) {
                return None;
            }
            // Text commands on their standard keys: the text system's own.
            if c.starts_with("text.") && info.is_some_and(|i| i.defaults.contains(k) && !i.customized) {
                return None;
            }
            return Some(c.as_str());
        }
        None
    }

    /// The first stroke of a multi-stroke shortcut active in `contexts`
    /// (`cmd-k` of `cmd-k cmd-d`): the one of `keys` it is, else `None`.
    /// `None` too when a shortcut of one stroke takes the key.
    pub fn chord_start(&self, keys: &[String], contexts: &[&str]) -> Option<String> {
        for k in keys {
            if self.active.get(k).is_some_and(|cs| cs.iter().any(|c| self.applies(c, contexts))) {
                return None;
            }
        }
        for (binding, commands) in &self.active {
            let Some((first, _)) = binding.split_once(' ') else { continue };
            if keys.iter().any(|k| k == first) && commands.iter().any(|c| self.applies(c, contexts)) {
                return Some(first.to_string());
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn n(s: &str) -> Option<String> {
        normalize(s)
    }

    #[test]
    fn normalizes_like_the_rust_app() {
        assert_eq!(n("shift-cmd-d").as_deref(), Some("cmd-shift-d"));
        assert_eq!(n("cmd-shift-d").as_deref(), Some("cmd-shift-d"));
        assert_eq!(n("cmd-alt-left").as_deref(), Some("alt-cmd-left"));
        assert_eq!(n("shift-cmd-z").as_deref(), Some("cmd-shift-z"));
        assert_eq!(n("cmd--").as_deref(), Some("cmd--"));
        assert_eq!(n("-").as_deref(), Some("-"));
        assert_eq!(n("ctrl-cmd-space").as_deref(), Some("ctrl-cmd-space"));
        assert_eq!(n("cmd-D").as_deref(), Some("cmd-shift-d"));
        assert_eq!(n("f2").as_deref(), Some("f2"));
        assert_eq!(n("cmd-k cmd-s").as_deref(), Some("cmd-k cmd-s"));
        assert_eq!(n(""), None);
        assert_eq!(n("cmd-"), None);
        assert_eq!(n("cmd-a-b"), None);
    }

    #[test]
    fn displays_in_mac_order() {
        assert_eq!(display("cmd-shift-d"), "⇧⌘D");
        assert_eq!(display("alt-cmd-enter"), "⌥⌘↩");
        assert_eq!(display("ctrl-alt-shift-cmd-left"), "⌃⌥⇧⌘←");
        assert_eq!(display("cmd-["), "⌘[");
        assert_eq!(display("f2"), "F2");
        assert_eq!(display("fn-f"), "fn F");
        assert_eq!(display("cmd-k cmd-s"), "⌘K ⌘S");
    }

    #[test]
    fn contexts_overlap() {
        assert!(overlap(None, Some("Editor")));
        assert!(overlap(Some("Workspace"), Some("FindBar")));
        assert!(overlap(Some("Editor || FindBar"), Some("FindBar")));
        assert!(!overlap(Some("Editor"), Some("FindBar")));
        assert!(!overlap(Some("FindBar"), Some("Editor")));
    }

    #[test]
    fn shortcuts_need_a_modifier() {
        let ok = |k: &str, id: &str| acceptable(&KeyStroke::parse(k).unwrap(), id);
        assert!(ok("cmd-d", "file.new-note"));
        assert!(ok("shift-cmd-enter", "daily-notes.today"));
        assert!(ok("f2", "file.rename"));
        assert!(!ok("d", "file.new-note"));
        assert!(!ok("shift-d", "daily-notes.today"));
        assert!(ok("space", "text.indent"));
        assert!(ok("shift-home", "text.select-line-start"));
    }

    fn ck(id: &str, defaults: &[&str], context: Option<&str>) -> CommandKeys {
        CommandKeys { id: id.into(), defaults: defaults.iter().map(|s| s.to_string()).collect(), context: context.map(str::to_string) }
    }

    #[test]
    fn stronger_layers_displace_weaker_ones() {
        let commands = [
            ck("text.select-line-start", &["cmd-shift-left", "shift-home"], Some("Editor")),
            ck("daily-notes.previous", &["alt-cmd-left"], Some("Workspace")),
            ck("find.close", &["escape"], Some("FindBar")),
            ck("text.cancel", &["escape"], Some("Editor")),
            ck("file.save", &["cmd-s"], None),
        ];
        let user: BTreeMap<String, Vec<String>> = [("daily-notes.previous".to_string(), vec!["cmd-shift-left".to_string()])].into_iter().collect();
        let b = resolve(&commands, &user);
        let find = |id: &str, k: &str| b.iter().find(|x| x.command == id && x.keys == k).unwrap().clone();
        assert!(!find("text.select-line-start", "cmd-shift-left").active);
        assert_eq!(find("text.select-line-start", "cmd-shift-left").conflict.as_deref(), Some("daily-notes.previous"));
        assert!(find("text.select-line-start", "shift-home").active);
        assert!(find("daily-notes.previous", "cmd-shift-left").active);
        assert_eq!(find("daily-notes.previous", "cmd-shift-left").conflict.as_deref(), Some("text.select-line-start"));
        // Different contexts don't meet.
        assert!(find("find.close", "escape").active);
        assert!(find("text.cancel", "escape").active);
        assert_eq!(find("text.cancel", "escape").conflict, None);
        // Layer order.
        let layers: Vec<KeyLayer> = b.iter().map(|x| x.layer).collect();
        let mut sorted = layers.clone();
        sorted.sort();
        assert_eq!(layers, sorted);
        assert_eq!(layers.last(), Some(&KeyLayer::User));
    }

    #[test]
    fn the_user_layer_wins() {
        let commands = [
            ck("daily-notes.today", &["cmd-shift-enter"], Some("Workspace")),
            ck("format.toggle-task", &["cmd-l", "cmd-enter"], Some("Editor")),
            ck("greedy.save", &[], Some("Workspace")),
            ck("file.save", &["cmd-s"], None),
        ];
        let user: BTreeMap<String, Vec<String>> = [
            ("daily-notes.today".to_string(), vec!["alt-cmd-enter".to_string()]),
            ("format.toggle-task".to_string(), vec![]),
            ("greedy.save".to_string(), vec!["cmd-s".to_string()]),
        ]
        .into_iter()
        .collect();
        let b = resolve(&commands, &user);
        let keys: Vec<&str> = b.iter().filter(|x| x.command == "daily-notes.today").map(|x| x.keys.as_str()).collect();
        assert_eq!(keys, ["alt-cmd-enter"]);
        assert!(b.iter().all(|x| x.command != "format.toggle-task"));
        // The user can take any key, a standard one too.
        assert!(b.iter().find(|x| x.command == "greedy.save").unwrap().active);
        assert!(!b.iter().find(|x| x.command == "file.save").unwrap().active);
    }

    #[test]
    fn the_keymap_file_is_read_leniently() {
        let user = parse_keymap(r#"{"go.back": ["cmd-["], "x": "nope", "y": [1], "daily-notes.previous": []}"#);
        assert_eq!(user.len(), 2);
        assert_eq!(user["go.back"], ["cmd-["]);
        assert!(user["daily-notes.previous"].is_empty());
        assert!(parse_keymap("not json").is_empty());
        let back = parse_keymap(&keymap_json(&user));
        assert_eq!(back, user);
    }

    #[test]
    fn renamed_commands_keep_their_shortcuts() {
        let user = parse_keymap(r#"{"outline.fold": ["cmd-y"], "outline.next-block": [], "outline.focus": ["cmd-1"], "list.focus": ["cmd-2"], "go.back": ["cmd-["]}"#);
        assert_eq!(user["list.fold"], ["cmd-y"]);
        assert!(user["list.next-item"].is_empty());
        assert_eq!(user["list.focus"], ["cmd-2"], "the new id named too: it wins");
        assert_eq!(user["go.back"], ["cmd-["]);
        assert!(user.keys().all(|id| !id.starts_with("outline.")), "{user:?}");
        // Written back under the new ids.
        assert!(!keymap_json(&user).contains("outline."));
        // Every new id is a command.
        for (_, new) in RENAMED {
            assert!(crate::plugins::all_commands().iter().any(|c| c.id == *new), "{new}");
        }
    }

    #[test]
    fn the_table_dispatches_by_context_and_chords() {
        let commands = vec![
            (ck("go.back", &["cmd-["], None), true),
            (ck("edit.second", &["cmd-k cmd-d"], Some("Editor")), false),
            (ck("text.move-left", &["left"], Some("Editor")), false),
            (ck("window.next-tab", &["cmd-shift-]", "ctrl-tab"], None), true),
        ];
        let table = KeyTable::build(&commands, &BTreeMap::new(), 1);
        let keys = |s: &str| vec![s.to_string()];
        // A menu item's own first key: the menu bar's.
        assert_eq!(table.command_for(&keys("cmd-["), &["Workspace"]), None);
        // Its second key: the table's.
        assert_eq!(table.command_for(&keys("ctrl-tab"), &["Workspace"]), Some("window.next-tab"));
        // Text keys stay with the text system.
        assert_eq!(table.command_for(&keys("left"), &["Workspace", "Editor"]), None);
        // Chords: the first stroke, only where the command applies.
        assert_eq!(table.chord_start(&keys("cmd-k"), &["Workspace", "Editor"]).as_deref(), Some("cmd-k"));
        assert_eq!(table.chord_start(&keys("cmd-k"), &["Workspace"]), None);
        assert_eq!(table.command_for(&keys("cmd-k cmd-d"), &["Editor"]), Some("edit.second"));
    }
}
