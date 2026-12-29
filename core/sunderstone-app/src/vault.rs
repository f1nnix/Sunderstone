//! The vault: a folder of Markdown notes, its sidebar tree and link index,
//! and keeping up with the disk (Swift `Vault`, `MainWindowController`'s
//! vault part, `SunderstoneApp`'s polling; spec-app.md §2.3, §2.4, §3.1).
//!
//! Sources of truth, fastest first: the watcher (`WatchOp::Start`, a stream
//! with a generation), a check of every open note each second, and a full
//! rescan every ten seconds and on activation. Rescans are coalesced: one
//! running plus one queued. Between scans the tree follows the core's own
//! changes (a created note, a rename) at once, so the sidebar never lags.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use crate::capabilities::*;
use crate::index::VaultIndex;
use crate::model::{Model, Reply};
use crate::paths::{self, display_name, file_name, has_hidden_component, is_note, parent};
use crate::{Out, agents, files, notes, panes, sidebar, switcher, windows};

/// The open note is checked this often; every tenth tick rescans.
pub const POLL_MS: u64 = 1000;
pub const RESCAN_TICKS: u64 = 10;

/// A file or folder in the sidebar tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Node {
    /// Vault-relative path (a note's with `.md`).
    pub path: String,
    /// A note's name without `.md`, a folder's name.
    pub name: String,
    pub folder: bool,
    /// Survives renames and moves, so folder state can follow them.
    pub id: FileId,
    pub children: Vec<Node>,
}

#[derive(Debug)]
pub struct Vault {
    /// Absolute, no trailing `/`.
    pub root: String,
    /// The folder's name: the window title.
    pub name: String,
    /// Bumped by every vault opened: answers for another one are dropped.
    pub generation: u64,
    /// The last scan, as amended by the core's own changes since.
    entries: Vec<ScanEntry>,
    pub tree: Arc<Vec<Node>>,
    pub index: Arc<VaultIndex>,
    scanning: bool,
    scan_queued: bool,
    pub watch_generation: u64,
    /// The watcher was started and not dropped (a missing root drops it).
    pub watching: bool,
    tick: u64,
}

impl Vault {
    pub fn new(root: &str, generation: u64) -> Vault {
        let root = root.trim_end_matches('/');
        let root = if root.is_empty() { "/" } else { root };
        Vault {
            root: root.to_string(),
            name: file_name(root).to_string(),
            generation,
            entries: Vec::new(),
            tree: Arc::new(Vec::new()),
            index: Arc::new(VaultIndex::default()),
            scanning: false,
            scan_queued: false,
            watch_generation: 0,
            watching: false,
            tick: 0,
        }
    }

    pub fn abs(&self, rel: &str) -> String {
        paths::join(&self.root, rel)
    }

    pub fn rel(&self, path: &str) -> Option<String> {
        paths::to_rel(&self.root, path)
    }

    /// A new scan; unchanged results keep their `Arc`s.
    pub fn install(&mut self, entries: Vec<ScanEntry>) {
        let mut entries: Vec<ScanEntry> = entries.into_iter().filter(|e| !e.rel.is_empty() && !has_hidden_component(&e.rel)).collect();
        entries.sort_by(|a, b| a.rel.cmp(&b.rel).then(a.folder.cmp(&b.folder)));
        entries.dedup_by(|a, b| a.rel == b.rel);
        if entries == self.entries {
            return;
        }
        // Only edited notes: the tree and the index stay as they are.
        let same = entries.len() == self.entries.len()
            && entries.iter().zip(&self.entries).all(|(a, b)| a.rel == b.rel && a.folder == b.folder && a.id == b.id && a.birth_ns == b.birth_ns);
        if same {
            self.entries = entries;
            return;
        }
        self.entries = entries;
        self.rebuild();
    }

    fn rebuild(&mut self) {
        let tree = build_tree(&self.entries);
        if *self.tree != tree {
            self.tree = Arc::new(tree);
        }
        let index = VaultIndex::build(&self.entries);
        if *self.index != index {
            self.index = Arc::new(index);
        }
    }

    /// When each file was last changed, as the last scan saw it.
    pub fn dates(&self) -> impl Iterator<Item = (&str, i128)> {
        self.entries.iter().filter(|e| !e.folder).filter_map(|e| Some((e.rel.as_str(), e.modified_ns?)))
    }

    /// Something the core made (before the next scan sees it).
    pub fn insert(&mut self, rel: &str, folder: bool, id: FileId) {
        if rel.is_empty() || self.entries.iter().any(|e| e.rel == rel) {
            return;
        }
        let mut dir = parent(rel);
        while !dir.is_empty() {
            if !self.entries.iter().any(|e| e.rel == dir) {
                self.entries.push(ScanEntry { rel: dir.to_string(), folder: true, id: FileId { dev: u64::MAX, ino: 0 }, birth_ns: None, modified_ns: None });
            }
            dir = parent(dir);
        }
        // Made just now: newer than anything the last scan saw (the next
        // scan says when exactly).
        self.entries.push(ScanEntry { rel: rel.to_string(), folder, id, birth_ns: None, modified_ns: None });
        self.entries.sort_by(|a, b| a.rel.cmp(&b.rel));
        self.rebuild();
    }

    /// `from` (and what is in it) is now at `to`.
    pub fn moved(&mut self, from: &str, to: &str) {
        for e in &mut self.entries {
            if let Some(p) = paths::remap(&e.rel, from, to) {
                e.rel = p;
            }
        }
        let mut dir = parent(to);
        while !dir.is_empty() {
            if !self.entries.iter().any(|e| e.rel == dir) {
                self.entries.push(ScanEntry { rel: dir.to_string(), folder: true, id: FileId { dev: u64::MAX, ino: 0 }, birth_ns: None, modified_ns: None });
            }
            dir = parent(dir);
        }
        self.entries.sort_by(|a, b| a.rel.cmp(&b.rel));
        self.rebuild();
    }

    /// `path` (and what is in it) is gone.
    pub fn removed(&mut self, path: &str) {
        self.entries.retain(|e| !paths::is_under(&e.rel, path));
        self.rebuild();
    }

    /// The first note: depth-first, a level's notes before its folders.
    pub fn first_note(&self) -> Option<String> {
        fn walk(nodes: &[Node]) -> Option<&str> {
            if let Some(n) = nodes.iter().find(|n| !n.folder) {
                return Some(&n.path);
            }
            nodes.iter().filter(|n| n.folder).find_map(|n| walk(&n.children))
        }
        walk(&self.tree).map(str::to_string)
    }

    /// A note or file of this path exists (as far as the core knows).
    pub fn exists(&self, path: &str) -> bool {
        self.index.has_file(path)
    }

    pub fn is_folder(&self, path: &str) -> bool {
        self.index.has_folder(path)
    }
}

/// Folders and notes, folders first, then by name (case-insensitive), at
/// every level. Attachments are indexed, not shown.
pub fn build_tree(entries: &[ScanEntry]) -> Vec<Node> {
    let folders: HashSet<&str> = entries.iter().filter(|e| e.folder).map(|e| e.rel.as_str()).collect();
    let mut by_parent: HashMap<&str, Vec<&ScanEntry>> = HashMap::new();
    for e in entries {
        if e.rel.is_empty() || has_hidden_component(&e.rel) || !(e.folder || is_note(file_name(&e.rel))) {
            continue;
        }
        let p = parent(&e.rel);
        if p.is_empty() || folders.contains(p) {
            by_parent.entry(p).or_default().push(e);
        }
    }
    fn make(dir: &str, by_parent: &HashMap<&str, Vec<&ScanEntry>>) -> Vec<Node> {
        let mut nodes: Vec<Node> = by_parent
            .get(dir)
            .map(|list| {
                list.iter()
                    .map(|e| Node {
                        path: e.rel.clone(),
                        name: display_name(&e.rel, e.folder).to_string(),
                        folder: e.folder,
                        id: e.id,
                        children: if e.folder { make(&e.rel, by_parent) } else { Vec::new() },
                    })
                    .collect()
            })
            .unwrap_or_default();
        nodes.sort_by(|a, b| {
            b.folder
                .cmp(&a.folder)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
                .then_with(|| a.name.cmp(&b.name))
                .then_with(|| a.path.cmp(&b.path))
        });
        nodes
    }
    make("", &by_parent)
}

// ----- answers ------------------------------------------------------------------

#[derive(Debug)]
pub enum VaultReply {
    /// The first scan of a vault being opened.
    Opened { generation: u64, out: FsOutput },
    Scanned { generation: u64, out: FsOutput },
    Watch { generation: u64, event: WatchEvent },
    Poll { generation: u64 },
}

/// A vault asked to open, waiting for its first scan.
#[derive(Debug)]
pub struct Opening {
    pub generation: u64,
    pub root: String,
    /// The note to open (absolute or vault-relative).
    pub note: Option<String>,
}

pub fn reply(model: &mut Model, reply: VaultReply, out: &mut Out) {
    match reply {
        VaultReply::Opened { generation, out: answer } => opened(model, generation, answer, out),
        VaultReply::Scanned { generation, out: answer } => scanned(model, generation, answer, out),
        VaultReply::Watch { generation, event } => watched(model, generation, event, out),
        VaultReply::Poll { generation } => poll(model, generation, out),
    }
}

// ----- opening -------------------------------------------------------------------

/// Open the vault at `root` (and `note`, else the last or first note). Only
/// a vault that scans opens; until then the old one stays.
pub fn open(model: &mut Model, root: String, note: Option<String>, out: &mut Out) {
    if !model.ready {
        model.pending_vault = Some((root, note));
        return;
    }
    let root = root.trim_end_matches('/').to_string();
    if root.is_empty() {
        return;
    }
    let generation = model.ids.serial();
    model.opening = Some(Opening { generation, root: root.clone(), note });
    out.fs(FsOp::Scan { root }, move |o| Reply::Vault(VaultReply::Opened { generation, out: o }));
}

fn opened(model: &mut Model, generation: u64, answer: FsOutput, out: &mut Out) {
    if model.opening.as_ref().is_none_or(|o| o.generation != generation) {
        return;
    }
    let Some(opening) = model.opening.take() else { return };
    let FsOutput::Scanned(entries) = answer else {
        // Not a folder, or gone: nothing changes (Swift: a silent failure).
        return;
    };
    // What was open is closed, also when it's the same folder again.
    crate::locks::input(model, crate::locks::LockInput::CloseAll, out);
    // The old vault's notes keep saving into it (they know their root).
    if let Some(old) = model.vault.take() {
        out.watch_stop(old.watch_generation);
    }
    let mut vault = Vault::new(&opening.root, generation);
    vault.install(entries);
    let root = vault.root.clone();
    model.vault = Some(vault);
    model.open_keys.clear();
    files::reset(model);
    windows::reset(model, out);
    sidebar::reset(model);
    model.switcher = None;
    crate::plugins::daily::vault_opened(model, out);
    let mut next = (*model.settings).clone();
    next.vault = Some(root.clone());
    crate::settings::set(model, next, out);
    start_watching(model, out);
    start_polling(model, out);
    agents::reset(model, out);
    crate::scripts::reset(model, out);
    panes::reset(model, out);
    crate::corpus::rescan(model, out);

    let Some(vault) = model.vault.as_ref() else { return };
    model.recent_notes = Arc::new(model.state.recent_notes(&root).iter().filter_map(|p| vault.rel(p)).collect());
    let exists = |p: &str| vault.index.note(p).is_some();
    let target = opening
        .note
        .as_deref()
        .and_then(|n| vault.rel(n))
        .filter(|p| exists(p))
        .or_else(|| model.state.last_note(&root).and_then(|n| vault.rel(n)).filter(|p| exists(p)))
        .or_else(|| vault.first_note());
    // The windows of the last launch: the target's comes forward.
    let saved: Vec<String> = model.state.tabs(&root).iter().filter_map(|t| vault.rel(t)).filter(|p| exists(p)).collect();
    let Some(target) = target else {
        windows::save_tabs(model, out);
        return;
    };
    if saved.len() > 1 {
        let chosen = saved.iter().position(|p| *p == target).unwrap_or(0);
        windows::restore(model, &saved, chosen, &target, out);
    } else {
        let w = windows::ensure_window(model);
        windows::open(model, w, &target, windows::OpenHow::default(), out);
    }
    // Once, when the vault opens, the tree shows where the note is.
    sidebar::reveal(model, &target);
}

/// Settings, state and keys are in: open the vault of the command line or
/// the settings.
pub fn ready(model: &mut Model, out: &mut Out) {
    let (root, note) = match model.pending_vault.take() {
        Some(v) => v,
        None if !model.shell.restore_vault => return,
        None => match model.settings.vault.clone() {
            Some(v) => (v, None),
            None => return,
        },
    };
    open(model, root, note, out);
}

// ----- scanning ------------------------------------------------------------------

/// A background rescan, coalesced (one running plus one queued).
pub fn rescan(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_mut() else { return };
    if vault.scanning {
        vault.scan_queued = true;
        return;
    }
    vault.scanning = true;
    let generation = vault.generation;
    out.fs(FsOp::Scan { root: vault.root.clone() }, move |o| Reply::Vault(VaultReply::Scanned { generation, out: o }));
}

fn scanned(model: &mut Model, generation: u64, answer: FsOutput, out: &mut Out) {
    let Some(vault) = model.vault.as_mut().filter(|v| v.generation == generation) else { return };
    vault.scanning = false;
    let queued = std::mem::take(&mut vault.scan_queued);
    match answer {
        FsOutput::Scanned(entries) => {
            let restart = !vault.watching;
            let old_tree = vault.tree.clone();
            vault.install(entries);
            if !Arc::ptr_eq(&old_tree, &vault.tree) {
                sidebar::tree_changed(model, &old_tree);
                switcher::refresh(model);
            }
            if restart {
                start_watching(model, out);
            }
            notes::resolve_missing(model, out);
            panes::rescan(model, out);
            crate::corpus::rescan(model, out);
        }
        FsOutput::NotFound => {
            // The root went missing: an empty tree, no watcher, and the
            // open notes are missing.
            let old_tree = vault.tree.clone();
            vault.install(Vec::new());
            vault.watching = false;
            let stop = vault.watch_generation;
            out.watch_stop(stop);
            sidebar::tree_changed(model, &old_tree);
            notes::root_missing(model, out);
            panes::removed(model, "");
        }
        _ => {}
    }
    if queued {
        rescan(model, out);
    }
}

// ----- watching and polling -------------------------------------------------------

fn start_watching(model: &mut Model, out: &mut Out) {
    let generation = model.ids.serial();
    let Some(vault) = model.vault.as_mut() else { return };
    if vault.watch_generation != 0 {
        out.watch_stop(vault.watch_generation);
    }
    vault.watch_generation = generation;
    vault.watching = true;
    out.watch(vault.root.clone(), generation);
}

fn watched(model: &mut Model, generation: u64, event: WatchEvent, out: &mut Out) {
    let Some(vault) = model.vault.as_ref().filter(|v| v.watch_generation == generation) else { return };
    let root = vault.root.clone();
    match event {
        WatchEvent::Changed { structure, paths } => {
            let changed: Vec<String> = paths.iter().filter_map(|p| paths::to_rel(&root, p)).collect();
            // Atomic saves (ours and others') land as renames onto the
            // note: the tree is the same. A note that went is found by its
            // own check, which rescans. Panes and the notes they show
            // aren't the tree's: their own checks follow them.
            let only_open_notes = !changed.is_empty()
                && changed.iter().all(|p| {
                    (vault.index.has_file(p) && model.notes.iter().any(|n| n.root == root && n.path == *p))
                        || panes::is_pane_path(p)
                        || agents::is_skill_path(p)
                        || crate::scripts::is_script_path(p)
                        || (vault.index.has_file(p) && model.panes.knows(p))
                });
            notes::check_paths(model, &changed, out);
            panes::watched(model, &changed, out);
            crate::corpus::watched(model, &changed, out);
            agents::watched(model, &changed, out);
            crate::scripts::watched(model, &changed, out);
            if structure && !only_open_notes {
                rescan(model, out);
            }
        }
        WatchEvent::Resync => {
            start_watching(model, out);
            notes::check_all(model, out);
            panes::resync(model, out);
            rescan(model, out);
        }
    }
}

fn start_polling(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let generation = vault.generation;
    out.time(TimeOp::Sleep { ms: POLL_MS }, move |_| Reply::Vault(VaultReply::Poll { generation }));
}

/// Every second: the open notes' stamps; every ten, a rescan.
fn poll(model: &mut Model, generation: u64, out: &mut Out) {
    let Some(vault) = model.vault.as_mut().filter(|v| v.generation == generation) else { return };
    if model.quitting {
        return;
    }
    vault.tick += 1;
    let rescan_now = vault.tick % RESCAN_TICKS == 0 || !vault.watching;
    notes::check_windows(model, out);
    if rescan_now {
        rescan(model, out);
    }
    start_polling(model, out);
}

/// The app or a window became active: check the notes, rescan.
pub fn activated(model: &mut Model, out: &mut Out) {
    if model.vault.is_none() {
        return;
    }
    notes::check_windows(model, out);
    rescan(model, out);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::index::tests::entries;

    #[test]
    fn scan_builds_the_tree() {
        let mut v = Vault::new("/v", 1);
        v.install(entries(&["b.md", "A.md", "Folder/c.md", "Folder/img.png", ".hidden/x.md", "node_modules/y.md", "notes.txt"]));
        let names: Vec<&str> = v.tree.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(names, ["Folder", "A", "b"]);
        let inner: Vec<&str> = v.tree[0].children.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(inner, ["c"]);
        assert_eq!(v.first_note().as_deref(), Some("A.md"));
        assert_eq!(v.name, "v");
    }

    #[test]
    fn the_first_note_is_found_depth_first() {
        let mut v = Vault::new("/v", 1);
        v.install(entries(&["B/x.md", "A/Inner/y.md", "A/img.png"]));
        assert_eq!(v.first_note().as_deref(), Some("A/Inner/y.md"));
        v.install(Vec::new());
        assert_eq!(v.first_note(), None);
    }

    #[test]
    fn the_tree_follows_the_cores_own_changes() {
        let mut v = Vault::new("/v", 1);
        v.install(entries(&["F/a.md", "b.md"]));
        let before = v.tree.clone();
        v.insert("F/New.md", false, FileId { dev: 1, ino: 7 });
        assert!(!Arc::ptr_eq(&before, &v.tree));
        assert!(v.exists("F/New.md"));
        v.moved("F", "G");
        assert!(v.exists("G/New.md") && v.exists("G/a.md") && !v.exists("F/a.md"));
        assert_eq!(v.index.by_id.get(&FileId { dev: 1, ino: 7 }).map(String::as_str), Some("G/New.md"));
        v.removed("G");
        assert_eq!(v.tree.len(), 1);
        // The same scan again keeps the tree.
        v.install(entries(&["x.md", "y.md"]));
        let tree = v.tree.clone();
        v.install(entries(&["x.md", "y.md"]));
        assert!(Arc::ptr_eq(&tree, &v.tree));
    }
}
