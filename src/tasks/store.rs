//! Safire's record of the reminders it created: which task each one mirrors
//! and the state both sides last agreed on (the base of the three-way sync).
//!
//! One JSON file per vault in `~/Library/Application Support/Safire/Reminders/`,
//! written atomically. Keyed by the vault's path; a vault that was renamed
//! or moved on the same volume is recognised by its folder identity, so its
//! links aren't lost (which would duplicate every reminder).

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};

use chrono::NaiveDate;
use serde::{Deserialize, Serialize};

use crate::disk::{FileId, Stamp};

/// A task ↔ reminder pair and its last synced state.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Link {
    /// EKReminder `calendarItemIdentifier`.
    pub reminder: String,
    /// `calendarItemExternalIdentifier`, used if the identifier changes.
    #[serde(default)]
    pub external: Option<String>,
    /// The list the reminder was created in.
    pub list: String,
    /// Note the task was last seen in, relative to the vault.
    pub path: PathBuf,
    pub title: String,
    pub day: Option<NaiveDate>,
    pub done: bool,
    /// EventKit priority class: 0 none, 1 high, 5 medium, 9 low.
    pub priority: u8,
    /// When the task was first found missing from the notes (unix seconds).
    #[serde(default)]
    pub md_missing_since: Option<i64>,
    /// When the reminder was first found missing.
    #[serde(default)]
    pub rem_missing_since: Option<i64>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Store {
    pub version: u32,
    pub vault: PathBuf,
    #[serde(default)]
    pub vault_id: Option<FileId>,
    /// The Reminders list new reminders go to.
    pub list: Option<String>,
    /// Block id → link.
    pub links: BTreeMap<String, Link>,
    /// Block id → the list the task was planned into (from the planner),
    /// until the reminder is created or moved there.
    #[serde(default)]
    pub list_choices: BTreeMap<String, String>,
    #[serde(skip)]
    file: Option<PathBuf>,
    /// The file of a renamed vault's store, removed once saved under the new name.
    #[serde(skip)]
    adopted: Option<PathBuf>,
}

fn dir() -> Option<PathBuf> {
    Some(dirs::config_dir()?.join("Safire").join("Reminders"))
}

/// FNV-1a: stable across Rust versions, unlike `DefaultHasher`.
fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf29ce484222325u64, |h, b| (h ^ *b as u64).wrapping_mul(0x100000001b3))
}

impl Store {
    /// The store for `vault` (empty if there is none yet).
    pub fn load(vault: &Path) -> Store {
        Self::load_in(dir(), vault)
    }

    fn load_in(dir: Option<PathBuf>, vault: &Path) -> Store {
        let vault_id = Stamp::of(vault).ok().map(|s| s.id());
        let Some(dir) = dir else { return Store { vault: vault.to_path_buf(), vault_id, ..Default::default() } };
        let file = dir.join(format!("{:016x}.json", fnv(vault.to_string_lossy().as_bytes())));
        let read = |p: &Path| -> Option<Store> { serde_json::from_str(&std::fs::read_to_string(p).ok()?).ok() };
        let mut adopted = None;
        let mut store = read(&file)
            .or_else(|| {
                // The vault may have been renamed or moved: same folder, new path.
                let id = vault_id?;
                std::fs::read_dir(&dir)
                    .ok()?
                    .filter_map(|e| e.ok())
                    .filter_map(|e| read(&e.path()).map(|s| (e.path(), s)))
                    .find(|(_, s)| s.vault_id == Some(id) && !s.vault.exists())
                    .map(|(old, s)| {
                        adopted = Some(old);
                        s
                    })
            })
            .unwrap_or_default();
        store.version = 1;
        store.vault = vault.to_path_buf();
        store.vault_id = vault_id;
        store.file = Some(file);
        store.adopted = adopted;
        store
    }

    /// Make `list` the one new reminders go to. The reminders in the old one
    /// move there too; those planned into a list of their own stay put.
    pub fn set_default_list(&mut self, list: String) {
        let Some(old) = self.list.replace(list.clone()).filter(|old| *old != list) else { return };
        for (id, link) in &self.links {
            if link.list == old {
                self.list_choices.entry(id.clone()).or_insert_with(|| list.clone());
            }
        }
    }

    /// Write atomically (temp file + rename).
    pub fn save(&self) -> io::Result<()> {
        let Some(file) = &self.file else { return Ok(()) };
        if let Some(parent) = file.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let json = serde_json::to_string_pretty(self).map_err(io::Error::other)?;
        let tmp = file.with_extension(format!("json.tmp-{}", std::process::id()));
        std::fs::write(&tmp, json)?;
        std::fs::rename(&tmp, file)?;
        if let Some(old) = &self.adopted
            && old != file
        {
            let _ = std::fs::remove_file(old);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_and_follows_a_moved_vault() {
        let base = std::env::temp_dir().join(format!("safire-store-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let dir = base.join("db");
        let vault = base.join("Vault");
        std::fs::create_dir_all(&vault).unwrap();
        let mut store = Store::load_in(Some(dir.clone()), &vault);
        assert!(store.links.is_empty());
        store.list = Some("L".into());
        store.links.insert(
            "a1".into(),
            Link {
                reminder: "R".into(),
                external: None,
                list: "L".into(),
                path: "Note.md".into(),
                title: "T".into(),
                day: NaiveDate::from_ymd_opt(2026, 11, 14),
                done: false,
                priority: 0,
                md_missing_since: None,
                rem_missing_since: None,
            },
        );
        store.save().unwrap();
        let again = Store::load_in(Some(dir.clone()), &vault);
        assert_eq!(again.links, store.links);
        // Rename the vault folder: the links come along.
        let moved = base.join("Renamed");
        std::fs::rename(&vault, &moved).unwrap();
        let after = Store::load_in(Some(dir.clone()), &moved);
        assert_eq!(after.links, store.links);
        assert_eq!(after.list.as_deref(), Some("L"));
        after.save().unwrap();
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        let _ = std::fs::remove_dir_all(&base);
    }
}
