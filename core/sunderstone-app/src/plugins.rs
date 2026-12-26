//! Plugins: what Sunderstone does beyond notes, the editor and the panes, each
//! a unit of its own that the core only knows through this registry. A
//! plugin brings:
//! * commands ([`Plugin::commands`]), with names, keys and menu places,
//!   each put in the command list after a core command
//!   ([`PluginCommand::after`]), so the menus read as one;
//! * its links (`sunderstone://<link>/…`);
//! * its settings, kept in the vault (`.sunderstone/plugins/<id>/settings.json`):
//!   every device that opens the vault works alike;
//! * what it does when a vault opens, and its jobs.
//!
//! Built in, always on (they can't be removed): Daily Notes ([`daily`]).
//! What plugins do they do through the core's own operations (open a note,
//! make one from a template, add to it, the editor's selection), as the API
//! offers them to agents and scripts.

pub mod daily;

use std::sync::LazyLock;

use crate::Out;
use crate::commands::{self, CommandSpec};
use crate::model::Model;

/// A plugin's command and where it goes in the command list.
#[derive(Clone, Copy, Debug)]
pub struct PluginCommand {
    pub spec: CommandSpec,
    /// The core command it follows (its menu place's neighbour); `None`:
    /// at the end.
    pub after: Option<&'static str>,
}

#[derive(Debug)]
pub struct Plugin {
    /// `daily-notes`: its settings' folder, `sunderstone://plugin/<id>/…`.
    pub id: &'static str,
    pub name: &'static str,
    pub description: &'static str,
    /// `sunderstone://<link>/…` (`daily`).
    pub link: &'static str,
    pub commands: &'static [PluginCommand],
}

impl Plugin {
    /// Its settings file, vault-relative.
    pub fn settings_path(&self) -> String {
        format!(".sunderstone/plugins/{}/settings.json", self.id)
    }

    pub fn owns(&self, command: &str) -> bool {
        self.commands.iter().any(|c| c.spec.id == command)
    }
}

/// The plugins, in order.
pub static BUILT_IN: &[&Plugin] = &[&daily::PLUGIN];

/// Every command: the core's, with the plugins' put after the ones they
/// follow.
pub fn all_commands() -> &'static [&'static CommandSpec] {
    static ALL: LazyLock<Vec<&'static CommandSpec>> = LazyLock::new(|| {
        let mut all: Vec<&'static CommandSpec> = commands::COMMANDS.iter().collect();
        for plugin in BUILT_IN {
            // Each after the one it follows, in the plugin's order.
            let mut last: Option<(&str, usize)> = None;
            for c in plugin.commands {
                let at = match (c.after, last) {
                    (Some(a), Some((prev, i))) if a == prev => i + 1,
                    (Some(a), _) => all.iter().position(|x| x.id == a).map_or(all.len(), |i| i + 1),
                    (None, _) => all.len(),
                };
                all.insert(at, &c.spec);
                last = c.after.map(|a| (a, at));
            }
        }
        all
    });
    &ALL
}

/// The plugin a command is of.
pub fn owner(command: &str) -> Option<&'static Plugin> {
    BUILT_IN.iter().copied().find(|p| p.owns(command))
}

/// Runs a plugin's command; whether one has it.
pub fn command(model: &mut Model, id: &str) -> bool {
    match owner(id).map(|p| p.id) {
        Some(daily::ID) => {
            daily::command(model, id);
            true
        }
        _ => false,
    }
}

/// A plugin's editor command, with the editor's text and selection.
pub fn run_in_editor(model: &mut Model, note: crate::ids::NoteId, id: &str, anchor: u32, head: u32, out: &mut Out) -> bool {
    match owner(id).map(|p| p.id) {
        Some(daily::ID) => {
            daily::run_in_editor(model, note, id, anchor, head, out);
            true
        }
        _ => false,
    }
}

/// A vault opened: each plugin reads its settings there.
pub fn vault_opened(model: &mut Model, out: &mut Out) {
    daily::vault_opened(model, out);
}

/// What the plugins are still reading (their settings): the API waits.
pub fn settling(model: &Model) -> bool {
    daily::reading_settings(model)
}
