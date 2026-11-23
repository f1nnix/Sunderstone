//! Shortcuts for menus, the key monitor and Settings ▸ Keyboard.
//!
//! Keys are written the way keymap.json stores them: strokes like
//! `cmd-shift-d` (modifiers `fn-ctrl-alt-cmd-shift-`, then the lowercase
//! key name: a character, `enter`, `left`, `f2`, …), chords as strokes
//! separated by one space. A shell builds that spelling from a key event
//! (each way of writing the press, e.g. `cmd-shift-]` and `cmd-}`) and asks
//! `Core::command_for_keys` / `Core::chord_start`, synchronously.

use konijn_app as app;
use konijn_app::keys::{self as core, KeyTable};

use crate::input::Focus;

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BindingLayer {
    /// Konijn's defaults.
    Builtin,
    /// A plugin's defaults.
    Plugin,
    /// keymap.json.
    User,
}

/// One shortcut of one command, after resolving the layers.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct KeyBindingItem {
    pub command: String,
    /// Canonical (`cmd-shift-left`).
    pub keys: String,
    /// As menus show it (`⇧⌘←`).
    pub display: String,
    pub layer: BindingLayer,
    /// The command whose shortcut this displaced (when active) or that
    /// displaced it (when not).
    pub conflict: Option<String>,
    pub active: bool,
}

pub(crate) fn table(t: &KeyTable) -> Vec<KeyBindingItem> {
    t.bindings
        .iter()
        .map(|b| KeyBindingItem {
            command: b.command.clone(),
            keys: b.keys.clone(),
            display: core::display(&b.keys),
            layer: match b.layer {
                core::KeyLayer::Builtin => BindingLayer::Builtin,
                core::KeyLayer::Plugin => BindingLayer::Plugin,
                core::KeyLayer::User => BindingLayer::User,
            },
            conflict: b.conflict.clone(),
            active: b.active,
        })
        .collect()
}

/// The key contexts the shell dispatches keys in with the keyboard at `focus`.
pub(crate) fn contexts(focus: Focus) -> Vec<&'static str> {
    app::Focus::from(focus).contexts()
}

/// `cmd-shift-d` for `shift-cmd-D`; `None` if it is not a shortcut.
#[uniffi::export]
pub fn normalize_keys(keys: String) -> Option<String> {
    core::normalize(&keys)
}

/// How menus show a shortcut: `⇧⌘D`, chords `⌘K ⌘S`.
#[uniffi::export]
pub fn display_keys(keys: String) -> String {
    core::display(&keys)
}

/// Whether a key typed on the Keyboard page can be a shortcut of `command`
/// (it needs ⌘, ⌃, ⌥ or fn, or is an F-key; text commands take any key).
/// Every stroke must qualify; `false` if it does not parse.
#[uniffi::export]
pub fn shortcut_acceptable(keys: String, command: String) -> bool {
    let strokes: Option<Vec<core::KeyStroke>> = keys.split_whitespace().map(core::KeyStroke::parse).collect();
    match strokes {
        Some(strokes) if !strokes.is_empty() => strokes.iter().all(|s| core::acceptable(s, &command)),
        _ => false,
    }
}
