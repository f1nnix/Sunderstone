//! Where Sunderstone keeps its own files (Swift `SupportFolder`):
//! `~/Library/Application Support/Sunderstone` on Apple platforms,
//! `$XDG_CONFIG_HOME/sunderstone` (else `~/.config/sunderstone`) elsewhere.

use std::fs;
use std::path::PathBuf;

use sunderstone_app::StoreFile;

/// A [`StoreFile`]'s name in the support folder.
pub fn file_name(file: StoreFile) -> &'static str {
    match file {
        StoreFile::Settings => "settings.json",
        StoreFile::State => "state.json",
        StoreFile::Keymap => "keymap.json",
        StoreFile::Mcp => "mcp.json",
    }
}

fn home() -> PathBuf {
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .or_else(std::env::home_dir)
        .unwrap_or_else(std::env::temp_dir)
}

/// This user's support folder for Sunderstone.
pub fn standard_dir() -> PathBuf {
    if cfg!(target_vendor = "apple") {
        home().join("Library/Application Support/Sunderstone")
    } else {
        let config = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .unwrap_or_else(|| home().join(".config"));
        config.join("sunderstone")
    }
}

/// A fresh private folder for a scripted run, removed when the runtime
/// shuts down.
pub fn ephemeral_dir() -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!("sunderstone-script-{}-{nanos}", std::process::id()));
    if let Err(err) = fs::create_dir_all(&dir) {
        log::error!("cannot create {}: {err}", dir.display());
    }
    dir
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_standard_folder() {
        let dir = standard_dir();
        if cfg!(target_vendor = "apple") {
            assert!(dir.ends_with("Library/Application Support/Sunderstone"), "{}", dir.display());
        } else {
            assert!(dir.ends_with("sunderstone"), "{}", dir.display());
        }
    }
}
