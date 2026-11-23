//! Where Konijn keeps its own files (Swift `SupportFolder`):
//! `~/Library/Application Support/Konijn` on Apple platforms,
//! `$XDG_CONFIG_HOME/konijn` (else `~/.config/konijn`) elsewhere.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use konijn_app::StoreFile;

/// A [`StoreFile`]'s name in the support folder.
pub fn file_name(file: StoreFile) -> &'static str {
    match file {
        StoreFile::Settings => "settings.json",
        StoreFile::State => "state.json",
        StoreFile::Keymap => "keymap.json",
        StoreFile::Mcp => "mcp.json",
    }
}

/// The names the app had before, newest first: Larch (November 2026), and
/// Safire (the Rust app, and the Swift app at first).
pub const LEGACY_NAMES: [&str; 2] = ["Larch", "Safire"];

fn home() -> PathBuf {
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .or_else(std::env::home_dir)
        .unwrap_or_else(std::env::temp_dir)
}

/// This user's support folder for Konijn.
pub fn standard_dir() -> PathBuf {
    if cfg!(target_vendor = "apple") {
        home().join("Library/Application Support/Konijn")
    } else {
        let config = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .unwrap_or_else(|| home().join(".config"));
        config.join("konijn")
    }
}

/// Where the app kept its files under its old names, newest first: next to
/// `dir`.
pub fn legacy_dirs(dir: &Path) -> Vec<PathBuf> {
    let parent = dir.parent().unwrap_or(dir);
    LEGACY_NAMES.iter().map(|name| parent.join(name)).collect()
}

/// On the first launch after a rename: copies the newest old folder there
/// is (settings, state, shortcuts, the Reminders sync's records) to
/// `target`, so everything carries on. The old folder is left as it was.
/// Nothing once `target` exists. Returns whether a folder was copied.
/// The copy is made beside `target` and renamed into place, so a copy cut
/// short is tried again on the next launch.
pub fn adopt_legacy_folder(target: &Path, legacy: &[PathBuf]) -> bool {
    if target.exists() {
        return false;
    }
    let Some(found) = legacy.iter().find(|dir| dir.is_dir()) else { return false };
    let Some(parent) = target.parent() else { return false };
    let name = target.file_name().map(|n| n.to_string_lossy()).unwrap_or_default();
    let staging = parent.join(format!(".{name}.adopting-{}", std::process::id()));
    let _ = fs::remove_dir_all(&staging);
    let copied = copy_tree(found, &staging).and_then(|()| fs::rename(&staging, target));
    match copied {
        Ok(()) => {
            log::info!("copied {} to {}", found.display(), target.display());
            true
        }
        Err(err) => {
            log::error!("cannot copy {} to {}: {err}", found.display(), target.display());
            let _ = fs::remove_dir_all(&staging);
            false
        }
    }
}

/// Copies a folder with everything in it; symlinks stay symlinks.
fn copy_tree(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let (src, dst) = (entry.path(), to.join(entry.file_name()));
        let kind = entry.file_type()?;
        if kind.is_symlink() {
            std::os::unix::fs::symlink(fs::read_link(&src)?, &dst)?;
        } else if kind.is_dir() {
            copy_tree(&src, &dst)?;
        } else {
            fs::copy(&src, &dst)?;
        }
    }
    Ok(())
}

/// A fresh private folder for a scripted run, removed when the runtime
/// shuts down.
pub fn ephemeral_dir() -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!("konijn-script-{}-{nanos}", std::process::id()));
    if let Err(err) = fs::create_dir_all(&dir) {
        log::error!("cannot create {}: {err}", dir.display());
    }
    dir
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_first_launch_after_the_rename_copies_the_old_folder() {
        let base = tempfile::tempdir().unwrap();
        let (legacy, current) = (base.path().join("Safire"), base.path().join("Konijn"));
        fs::create_dir_all(legacy.join("Reminders")).unwrap();
        fs::write(legacy.join("settings.json"), r#"{"vault":"/v"}"#).unwrap();
        fs::write(legacy.join("Reminders/abc.json"), "{}").unwrap();
        assert!(adopt_legacy_folder(&current, &[base.path().join("Larch"), legacy.clone()]));
        assert_eq!(fs::read_to_string(current.join("settings.json")).unwrap(), r#"{"vault":"/v"}"#);
        assert!(current.join("Reminders/abc.json").exists());
        assert!(legacy.join("settings.json").exists());
        // Once the new folder exists, it is left alone.
        fs::write(current.join("settings.json"), r#"{"vault":"/w"}"#).unwrap();
        assert!(!adopt_legacy_folder(&current, std::slice::from_ref(&legacy)));
        assert_eq!(fs::read_to_string(current.join("settings.json")).unwrap(), r#"{"vault":"/w"}"#);
    }

    #[test]
    fn the_last_names_folder_is_the_one_copied() {
        let base = tempfile::tempdir().unwrap();
        let (larch, safire, current) = (base.path().join("Larch"), base.path().join("Safire"), base.path().join("Konijn"));
        for (dir, vault) in [(&larch, "/larch"), (&safire, "/safire")] {
            fs::create_dir_all(dir).unwrap();
            fs::write(dir.join("settings.json"), format!(r#"{{"vault":"{vault}"}}"#)).unwrap();
        }
        assert!(adopt_legacy_folder(&current, &[larch, safire]));
        assert_eq!(fs::read_to_string(current.join("settings.json")).unwrap(), r#"{"vault":"/larch"}"#);
    }

    #[test]
    fn nothing_to_adopt() {
        let base = tempfile::tempdir().unwrap();
        let current = base.path().join("Konijn");
        assert!(!adopt_legacy_folder(&current, &legacy_dirs(&current)));
        assert!(!current.exists());
    }

    #[test]
    fn legacy_folders_sit_beside_the_current_one() {
        let dirs = legacy_dirs(Path::new("/x/Application Support/Konijn"));
        assert_eq!(dirs, [PathBuf::from("/x/Application Support/Larch"), PathBuf::from("/x/Application Support/Safire")]);
    }

    #[test]
    fn the_standard_folder() {
        let dir = standard_dir();
        if cfg!(target_vendor = "apple") {
            assert!(dir.ends_with("Library/Application Support/Konijn"), "{}", dir.display());
        } else {
            assert!(dir.ends_with("konijn"), "{}", dir.display());
        }
    }
}
