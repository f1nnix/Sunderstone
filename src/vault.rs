//! The vault: a folder of Markdown notes.

use std::collections::HashMap;
use std::io;
use std::path::{Path, PathBuf};

use crate::disk::{self, FileId, Stamp};
use crate::editor::layout::Resolver;

pub const NOTE_EXT: &str = "md";

#[derive(Clone, Debug)]
pub struct Node {
    pub path: PathBuf,
    pub name: String,
    pub is_dir: bool,
    pub children: Vec<Node>,
    /// Survives renames and moves, so folder state can follow them.
    pub id: FileId,
}

#[derive(Clone, Debug)]
pub struct NoteEntry {
    pub stem: String,
    pub stem_lower: String,
    /// Relative path without extension, with `/` separators.
    pub rel: String,
    pub path: PathBuf,
}

/// Everything the editor needs to know about the vault: link resolution,
/// completion and attachment storage.
#[derive(Default)]
pub struct VaultIndex {
    pub root: PathBuf,
    /// Folder (relative to the root) for pasted and dropped files.
    pub attachments_folder: String,
    pub notes: Vec<NoteEntry>,
    /// Lowercase file name → path, for every file (notes and attachments).
    files: HashMap<String, PathBuf>,
    /// File identity → current path, for notes and folders. Lets an open
    /// note follow external renames and moves (including of its folder).
    pub by_id: HashMap<FileId, PathBuf>,
}

impl Resolver for VaultIndex {
    fn note_exists(&self, target: &str) -> bool {
        self.resolve_note(target).is_some()
    }

    fn resolve_file(&self, target: &str) -> Option<PathBuf> {
        let target = target.trim().replace("%20", " ");
        if target.is_empty() {
            return None;
        }
        let direct = self.root.join(&target);
        if direct.is_file() {
            return Some(direct);
        }
        let name = Path::new(&target).file_name()?.to_string_lossy().to_lowercase();
        self.files.get(&name).cloned()
    }
}

impl VaultIndex {
    /// The index of a vault with nothing in it.
    pub fn empty(root: PathBuf) -> Self {
        Self { root, ..Default::default() }
    }

    pub fn resolve_note(&self, target: &str) -> Option<PathBuf> {
        let target = target.trim().trim_end_matches(".md");
        if target.is_empty() {
            return None;
        }
        let lower = target.to_lowercase();
        if lower.contains('/') {
            return self.notes.iter().find(|n| n.rel.to_lowercase() == lower).map(|n| n.path.clone());
        }
        self.notes
            .iter()
            .filter(|n| n.stem_lower == lower)
            .min_by_key(|n| n.rel.len())
            .map(|n| n.path.clone())
    }

    /// Fuzzy-matched note names for `[[` completion and the quick switcher.
    pub fn complete(&self, query: &str, limit: usize) -> Vec<String> {
        self.search(query, limit).into_iter().map(|n| self.link_name(n)).collect()
    }

    pub fn search(&self, query: &str, limit: usize) -> Vec<&NoteEntry> {
        let mut scored: Vec<(i32, &NoteEntry)> = self
            .notes
            .iter()
            .filter_map(|n| {
                let stem = fuzzy_score(query, &n.stem);
                let rel = fuzzy_score(query, &n.rel).map(|s| s - 5);
                stem.max(rel).map(|s| (s, n))
            })
            .collect();
        scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.rel.len().cmp(&b.1.rel.len())));
        scored.into_iter().take(limit).map(|(_, n)| n).collect()
    }

    /// Shortest unambiguous link text for a note.
    pub fn link_name(&self, note: &NoteEntry) -> String {
        let dupes = self.notes.iter().filter(|n| n.stem_lower == note.stem_lower).count();
        if dupes > 1 { note.rel.clone() } else { note.stem.clone() }
    }

    /// Make a dropped file available in the vault (copying it into the
    /// attachments folder when it lives outside). Returns its file name.
    pub fn import_file(&self, path: &Path) -> Option<String> {
        if self.root.as_os_str().is_empty() || !path.is_file() {
            return None;
        }
        let name = path.file_name()?.to_string_lossy().to_string();
        if path.starts_with(&self.root) {
            return Some(name);
        }
        let dir = self.attachments_dir();
        std::fs::create_dir_all(&dir).ok()?;
        let target = unique_path(&dir, &path.file_stem()?.to_string_lossy(), path.extension().map(|e| e.to_string_lossy()).as_deref());
        std::fs::copy(path, &target).ok()?;
        Some(target.file_name()?.to_string_lossy().to_string())
    }

    fn attachments_dir(&self) -> PathBuf {
        let folder = self.attachments_folder.trim().trim_matches('/');
        if folder.is_empty() { self.root.clone() } else { self.root.join(folder) }
    }

    /// Store pasted image bytes; returns the file name to embed.
    pub fn save_attachment(&self, bytes: &[u8], ext: &str) -> Option<String> {
        if self.root.as_os_str().is_empty() {
            return None;
        }
        let dir = self.attachments_dir();
        std::fs::create_dir_all(&dir).ok()?;
        let stamp = local_timestamp().replace(['-', ' ', '.'], "");
        let mut name = format!("Pasted image {stamp}.{ext}");
        let mut n = 1;
        while dir.join(&name).exists() {
            name = format!("Pasted image {stamp} {n}.{ext}");
            n += 1;
        }
        std::fs::write(dir.join(&name), bytes).ok()?;
        Some(name)
    }
}

/// Local date and time as `2026-11-12 15.30.12` (safe in file names).
pub fn local_timestamp() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as libc::time_t)
        .unwrap_or(0);
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&secs, &mut tm) };
    format!(
        "{:04}-{:02}-{:02} {:02}.{:02}.{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

/// Subsequence match, case-insensitive. Higher is better.
pub fn fuzzy_score(query: &str, candidate: &str) -> Option<i32> {
    if query.is_empty() {
        return Some(0);
    }
    let q: Vec<char> = query.to_lowercase().chars().filter(|c| !c.is_whitespace()).collect();
    let c: Vec<char> = candidate.to_lowercase().chars().collect();
    let mut score = 0;
    let mut qi = 0;
    let mut last: Option<usize> = None;
    for (ci, ch) in c.iter().enumerate() {
        if qi < q.len() && *ch == q[qi] {
            score += 10;
            if last == Some(ci.wrapping_sub(1)) {
                score += 15;
            }
            if ci == 0 || matches!(c[ci - 1], ' ' | '-' | '_' | '/' | '.') {
                score += 20;
            }
            last = Some(ci);
            qi += 1;
        }
    }
    if qi < q.len() {
        return None;
    }
    if candidate.to_lowercase().starts_with(&query.to_lowercase()) {
        score += 50;
    }
    Some(score - c.len() as i32 / 4)
}

pub struct Vault {
    pub root: PathBuf,
    pub name: String,
    pub tree: Vec<Node>,
}

impl Vault {
    pub fn open(root: PathBuf) -> io::Result<(Self, VaultIndex)> {
        let root = root.canonicalize()?;
        let name = root.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        let mut vault = Self { root, name, tree: Vec::new() };
        let index = vault.rescan();
        Ok((vault, index))
    }

    pub fn rescan(&mut self) -> VaultIndex {
        match scan(&self.root) {
            Ok((tree, index)) => {
                self.tree = tree;
                index
            }
            Err(_) => VaultIndex { root: self.root.clone(), ..Default::default() },
        }
    }

    pub fn first_note(&self) -> Option<PathBuf> {
        fn walk(nodes: &[Node]) -> Option<PathBuf> {
            if let Some(n) = nodes.iter().find(|n| !n.is_dir) {
                return Some(n.path.clone());
            }
            for n in nodes.iter().filter(|n| n.is_dir) {
                if let Some(p) = walk(&n.children) {
                    return Some(p);
                }
            }
            None
        }
        walk(&self.tree)
    }

    pub fn create_note(&self, dir: &Path, base: &str) -> io::Result<PathBuf> {
        let path = unique_path(dir, base, Some(NOTE_EXT));
        std::fs::write(&path, "")?;
        Ok(path)
    }

    pub fn create_folder(&self, dir: &Path) -> io::Result<PathBuf> {
        let path = unique_path(dir, "Untitled folder", None);
        std::fs::create_dir(&path)?;
        Ok(path)
    }

    /// Rename a note or folder. `new_name` is the display name (no extension).
    pub fn rename(&self, path: &Path, new_name: &str) -> io::Result<PathBuf> {
        let new_name = sanitize(new_name);
        if new_name.is_empty() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "empty name"));
        }
        let parent = path.parent().unwrap_or(&self.root);
        let target = if path.is_dir() {
            parent.join(&new_name)
        } else {
            let ext = path.extension().map(|e| e.to_string_lossy().to_string()).unwrap_or_else(|| NOTE_EXT.into());
            parent.join(format!("{new_name}.{ext}"))
        };
        if target == path {
            return Ok(target);
        }
        let case_only = target.to_string_lossy().to_lowercase() == path.to_string_lossy().to_lowercase();
        if target.exists() && !case_only {
            return Err(io::Error::new(io::ErrorKind::AlreadyExists, "a file with that name already exists"));
        }
        std::fs::rename(path, &target)?;
        Ok(target)
    }

    pub fn trash(&self, path: &Path) -> io::Result<()> {
        disk::move_to_trash(path)
    }

    /// Rewrite `[[old]]`-style links in every note after a rename.
    /// Returns the notes that were changed.
    pub fn update_links(&self, index: &VaultIndex, old_stem: &str, new_stem: &str) -> Vec<PathBuf> {
        if old_stem == new_stem {
            return Vec::new();
        }
        let pattern = format!(r"(!?\[\[){}(\s*(?:[#|][^\]]*)?\]\])", regex::escape(old_stem));
        let Ok(re) = regex::RegexBuilder::new(&pattern).case_insensitive(true).build() else {
            return Vec::new();
        };
        let mut changed = Vec::new();
        for note in &index.notes {
            let Ok(file) = disk::read_note(&note.path) else { continue };
            if file.lossy || !re.is_match(&file.text) {
                continue;
            }
            let replaced = re.replace_all(&file.text, |c: &regex::Captures| format!("{}{}{}", &c[1], new_stem, &c[2]));
            if replaced != file.text && disk::write_note(&note.path, &replaced, file.format).is_ok() {
                changed.push(note.path.clone());
            }
        }
        changed
    }
}

fn sanitize(name: &str) -> String {
    name.trim().replace(['/', '\\', ':'], "-").trim_matches('.').to_string()
}

fn unique_path(dir: &Path, base: &str, ext: Option<&str>) -> PathBuf {
    let make = |n: usize| {
        let stem = if n == 0 { base.to_string() } else { format!("{base} {n}") };
        match ext {
            Some(ext) => dir.join(format!("{stem}.{ext}")),
            None => dir.join(stem),
        }
    };
    let mut n = 0;
    while make(n).exists() {
        n += 1;
    }
    make(n)
}

fn is_hidden(name: &str) -> bool {
    name.starts_with('.') || name == "node_modules"
}

/// Scan a vault folder into the sidebar tree and the link index. Runs on a
/// background thread; only an unreadable root is an error.
pub fn scan(root: &Path) -> io::Result<(Vec<Node>, VaultIndex)> {
    let mut index = VaultIndex { root: root.to_path_buf(), ..Default::default() };
    std::fs::read_dir(root)?;
    let tree = scan_dir(root, root, &mut index);
    index.notes.sort_by_key(|n| n.rel.to_lowercase());
    Ok((tree, index))
}

fn scan_dir(dir: &Path, root: &Path, index: &mut VaultIndex) -> Vec<Node> {
    let mut nodes = Vec::new();
    let Ok(read) = std::fs::read_dir(dir) else {
        // Unreadable folder (permissions, vanished mid-scan): skip it, keep the rest.
        return nodes;
    };
    for entry in read.filter_map(|e| e.ok()) {
        let name = entry.file_name().to_string_lossy().to_string();
        if is_hidden(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(ft) = entry.file_type() else { continue };
        // Follow symlinks to files; never descend into symlinked folders (cycles).
        let meta = if ft.is_symlink() { std::fs::metadata(&path) } else { entry.metadata() };
        let Ok(meta) = meta else { continue };
        let id = Stamp::from_metadata(&meta).id();
        if meta.is_dir() {
            if ft.is_symlink() {
                continue;
            }
            let children = scan_dir(&path, root, index);
            index.by_id.insert(id, path.clone());
            nodes.push(Node { path, name, is_dir: true, children, id });
        } else if meta.is_file() {
            index.files.entry(name.to_lowercase()).or_insert_with(|| path.clone());
            let is_note = path.extension().is_some_and(|e| e.eq_ignore_ascii_case(NOTE_EXT));
            if is_note {
                let stem = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
                let rel_path = path.strip_prefix(root).unwrap_or(&path).with_extension("");
                let rel = rel_path.to_string_lossy().replace('\\', "/");
                index.by_id.insert(id, path.clone());
                index.notes.push(NoteEntry { stem_lower: stem.to_lowercase(), stem: stem.clone(), rel, path: path.clone() });
                nodes.push(Node { path, name: stem, is_dir: false, children: Vec::new(), id });
            }
        }
    }
    nodes.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.to_lowercase().cmp(&b.name.to_lowercase())));
    nodes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fuzzy() {
        assert!(fuzzy_score("wel", "Welcome").unwrap() > fuzzy_score("wel", "Jewel").unwrap_or(-100));
        assert!(fuzzy_score("xyz", "Welcome").is_none());
        assert!(fuzzy_score("sr", "Safire Roadmap").is_some());
    }

    #[test]
    fn timestamp_shape() {
        assert_eq!(local_timestamp().len(), 19);
    }
}
