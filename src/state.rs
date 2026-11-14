//! Small persisted app state (last vault, last note per vault, sidebar).

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Clone)]
#[serde(default)]
pub struct AppState {
    pub last_vault: Option<PathBuf>,
    pub last_notes: HashMap<String, PathBuf>,
    pub sidebar_visible: bool,
    pub sidebar_width: f32,
    pub text_scale: f32,
}

impl Default for AppState {
    fn default() -> Self {
        Self { last_vault: None, last_notes: HashMap::new(), sidebar_visible: true, sidebar_width: 250., text_scale: 1.0 }
    }
}

fn file() -> Option<PathBuf> {
    let dir = dirs::config_dir()?.join("Safire");
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir.join("state.json"))
}

impl AppState {
    pub fn load() -> Self {
        file()
            .and_then(|f| std::fs::read_to_string(f).ok())
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) {
        if crate::settings::ephemeral() {
            return;
        }
        if let (Some(f), Ok(s)) = (file(), serde_json::to_string_pretty(self)) {
            let _ = std::fs::write(f, s);
        }
    }

    pub fn last_note_for(&self, vault: &Path) -> Option<PathBuf> {
        self.last_notes.get(&vault.to_string_lossy().to_string()).cloned()
    }

    pub fn set_last_note(&mut self, vault: &Path, note: &Path) {
        self.last_notes.insert(vault.to_string_lossy().to_string(), note.to_path_buf());
    }
}
